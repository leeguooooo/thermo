import SystemServicesAPI
import ThermoUI
import AgentCore
import Charts
import CleanKit
import SwiftUI
import ThermoL10n

/// What happened in the last 15 minutes that can explain a curve: a program that started or
/// stopped keeping cores busy (with its project and agent), and every change Thermo itself made.
@MainActor
final class TimelineEvents: ObservableObject {
    private let available: @MainActor () -> Bool
    init(available: @escaping @MainActor () -> Bool = { true }) { self.available = available }
    static let window: TimeInterval = 900

    struct Event: Identifiable, Equatable {
        enum Kind: Equatable { case busy, calm, operation }
        let id = UUID()
        let time: Date
        let kind: Kind
        let text: String
        var symbol: String {
            switch kind {
            case .busy: return "flame"
            case .calm: return "leaf"
            case .operation: return "wrench.and.screwdriver"
            }
        }
    }

    @Published private(set) var events: [Event] = []
    private var busy: [String: Date] = [:]
    /// The name a program had when it got busy; once it has calmed down it may be gone from the hogs,
    /// and rebuilding a name from its id gives a path ("/Applications/LarkSuite.app").
    private var busyNames: [String: String] = [:]
    private var lastObserved = Date.distantPast
    private var lastJournal = Date.distantPast
    private var journal: [Event] = []

    /// A program counts as busy from 80% of a core and as calm again below 20%, so one that hovers
    /// around a threshold does not flood the timeline.
    static let busyCPU = 80.0, calmCPU = 20.0

    func observe(_ pulse: MachinePulse, now: Date = Date()) {
        guard available() else { return }
        var live: [Event] = events.filter { $0.kind != .operation }
        let byID = Dictionary(pulse.hogs.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        // Nobody watched during a pause: what ended in it is forgotten rather than timed, and what is
        // still busy is timed from now, without announcing it a second time.
        if now.timeIntervalSince(lastObserved) > HistoryChartSample.maximumInterval {
            for id in busy.keys {
                if (byID[id]?.cpu ?? 0) >= Self.busyCPU { busy[id] = now } else { busy[id] = nil; busyNames[id] = nil }
            }
        }
        lastObserved = now
        // A full list hides programs up to its lowest busiest entry, so a missing one may still be busy.
        // Rows added for their memory come after those and do not count.
        let listed = pulse.hogs.map(\.cpu).sorted(by: >)
        let unlistedCPU = listed.count >= MachinePulse.busiestLimit ? listed[MachinePulse.busiestLimit - 1] : 0
        for hog in pulse.hogs where hog.cpu >= Self.busyCPU && busy[hog.id] == nil {
            busy[hog.id] = now
            busyNames[hog.id] = Self.label(hog)
            live.append(Event(time: now, kind: .busy, text: tr("%1$@ became busy", Self.label(hog))))
        }
        for (id, since) in busy where (byID[id]?.cpu ?? unlistedCPU) < Self.calmCPU {
            busy[id] = nil
            let name = busyNames.removeValue(forKey: id) ?? byID[id].map(Self.label) ?? Self.name(fromID: id)
            live.append(Event(time: now, kind: .calm, text: tr("%1$@ calmed down after %2$@", name, Self.duration(now.timeIntervalSince(since)))))
        }
        publish(live, now: now)
    }

    /// Thermo's own operations from the shared history, re-read at most every 30 seconds.
    func refreshJournal(now: Date = Date(), read: () -> [OperationRecord] = { OperationJournal.read(limit: 40) }) {
        guard available(), now.timeIntervalSince(lastJournal) >= 30 else { return }
        lastJournal = now
        journal = read().filter { now.timeIntervalSince($0.time) <= Self.window }
            .map { Event(time: $0.time, kind: .operation, text: $0.title + ($0.subject.map { " · " + $0 } ?? "")) }
        publish(events.filter { $0.kind != .operation }, now: now)
    }

    private func publish(_ live: [Event], now: Date) {
        let cutoff = now.addingTimeInterval(-Self.window)
        let merged = (live + journal).filter { $0.time >= cutoff }.sorted { $0.time < $1.time }
        events = Array(merged.suffix(40))
    }

    func retire() { events=[];busy=[:];busyNames=[:];journal=[];lastObserved = .distantPast;lastJournal = .distantPast }
    /// "swift-build (thermo · Claude Code)" or "Google Chrome".
    static func label(_ hog: MachinePulse.Hog) -> String {
        let folder = hog.project.map { ($0 as NSString).lastPathComponent }.flatMap { $0.isEmpty || $0 == "~" ? nil : $0 }
        let origin = [folder, hog.owner].compactMap { $0 }
        return origin.isEmpty ? hog.name : hog.name + " (" + origin.joined(separator: " · ") + ")"
    }

    static func name(fromID id: String) -> String {
        String(id.split(separator: "|").first ?? Substring(id))
    }

    static func duration(_ seconds: TimeInterval) -> String {
        seconds >= 60 ? tr("%1$@ min", String(Int(seconds / 60))) : tr("%1$@ s", String(max(1, Int(seconds))))
    }
}

/// Swift Charts joins every point in a series, including across missing readings.
struct HistoryChartSample: Identifiable {
    static let maximumInterval: TimeInterval = 15

    let id: Int
    let time: Date
    let value: Double
    let segment: Int
    private(set) var isolated: Bool

    static func samples(_ history: [HistoryPoint], value key: KeyPath<HistoryPoint, Double?>) -> [Self] {
        // The longest configured polling interval is 5 s. Longer pauses should remain visible.
        samples(history, time: \.time, maximumInterval: maximumInterval) { $0[keyPath: key] }
    }

    static func samples<Point>(_ history: [Point], time: KeyPath<Point, Date>, maximumInterval: TimeInterval,
                               value read: (Point) -> Double?) -> [Self] {
        var samples: [Self] = []
        samples.reserveCapacity(history.count)
        var previous: Date?
        var segment = 0
        for (index, point) in history.enumerated() {
            guard let value = read(point), value.isFinite else {
                previous = nil
                continue
            }
            let at = point[keyPath: time]
            let elapsed = previous.map { at.timeIntervalSince($0) }
            let connected = elapsed.map { $0 > 0 && $0 <= maximumInterval } ?? false
            if connected {
                samples[samples.count - 1].isolated = false
            } else {
                segment = index
            }
            samples.append(Self(id: index, time: at, value: value, segment: segment, isolated: !connected))
            previous = at
        }
        return samples
    }
}

/// Share gap handling between the standalone sensor chart and the overview timeline.
struct TemperatureSeriesMarks: ChartContent {
    let cpu: [HistoryChartSample]
    let gpu: [HistoryChartSample]
    let unit: String
    let temperature: (Double) -> Double
    var interpolation: InterpolationMethod = .linear

    var body: some ChartContent {
        marks(cpu, sensor: "CPU")
        marks(gpu, sensor: "GPU")
    }

    @ChartContentBuilder
    private func marks(_ samples: [HistoryChartSample], sensor: String) -> some ChartContent {
        ForEach(samples) { sample in
            let x = PlottableValue.value("Time", sample.time)
            let y = PlottableValue.value(unit, temperature(sample.value))
            if sample.isolated {
                PointMark(x: x, y: y)
                    .symbolSize(22)
                    .foregroundStyle(by: .value("Sensor", sensor))
            } else {
                LineMark(x: x, y: y, series: .value("Segment", "\(sensor)-\(sample.segment)"))
                    .interpolationMethod(interpolation)
                    .foregroundStyle(by: .value("Sensor", sensor))
            }
        }
    }
}

/// Aligned CPU, GPU and load histories, inspected with one timestamp.
struct HeatTimeline: View {
    let history: [HistoryPoint]
    let events: [TimelineEvents.Event]
    var now = Date()
    @AppStorage(Settings.fahrenheit) private var fahrenheit = false
    @State private var span: PerformanceTimelineSpan = .fiveMinutes
    @State private var inspection: TimelineInspection?
    @State private var showingAllEvents = false

    var body: some View {
        let window = PerformanceTimelineWindow(history: inspection?.history ?? history, events: inspection?.events ?? events,
                                              end: inspection?.end ?? now, span: span, anchor: inspection?.zoomAnchor)
        let selected: HistoryPoint?
        if let inspection { selected = window.sample(near: inspection.time) }
        else { selected = window.latest }
        let cpu = HistoryChartSample.samples(window.history, value: \.cpu)
        let gpu = HistoryChartSample.samples(window.history, value: \.gpu)
        let load = HistoryChartSample.samples(window.history, value: \.timelineLoad)
        return VStack(alignment: .leading, spacing: Theme.Space.m) {
            HStack(alignment: .center, spacing: Theme.Space.s) {
                Label(tr("Performance timeline"), systemImage: "waveform.path.ecg")
                    .font(Theme.heading).foregroundStyle(Theme.textPrimary).accessibilityAddTraits(.isHeader)
                Spacer(minLength: Theme.Space.xs)
                Picker(tr("Chart time range"), selection: $span) {
                    ForEach(PerformanceTimelineSpan.allCases, id: \.self) { span in
                        Text(tr("%1$@ min", String(span.rawValue))).tag(span)
                    }
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
                .accessibilityIdentifier("performance.timeline.range")
            }
            .onChange(of: span) { _ in
                if let time = inspection?.time { inspection?.zoomAnchor = time }
            }

            VStack(alignment: .leading, spacing: Theme.Space.s) {
                inspectorHeader(selected, window: window)
                HStack(alignment: .top, spacing: Theme.Space.m) {
                    metric("CPU", value: sensorText(selected?.cpu), color: Theme.caution, id: "cpu")
                    metric("GPU", value: sensorText(selected?.gpu), color: gpuColor, id: "gpu")
                    metric(tr("load per core"), value: selected?.timelineLoad.map { String(format: "%.2f×", $0) } ?? "—",
                           color: Theme.accent, id: "load")
                }
            }
            .padding(Theme.Space.m)
            .background(RoundedRectangle(cornerRadius: Theme.radiusSmall, style: .continuous).fill(Theme.surfaceRaised))

            temperatureChart(window, cpu: cpu, gpu: gpu, selected: selected)
            loadChart(window, samples: load, selected: selected)
            peakLinks(window)
            if inspection == nil, !window.history.isEmpty {
                Label(tr("Click or drag either chart to inspect a time."), systemImage: "cursorarrow")
                    .font(Theme.caption).foregroundStyle(Theme.textTertiary)
            }
            if !window.events.isEmpty { eventList(window) }
        }
    }

    private var gpuColor: Color { Color(red: 1.0, green: 0.45, blue: 0.62) }

    private func inspectorHeader(_ selected: HistoryPoint?, window: PerformanceTimelineWindow) -> some View {
        let time = inspection?.time ?? selected?.time
        let hasReadings = [selected?.cpu, selected?.gpu, selected?.timelineLoad].contains { $0?.isFinite == true }
        return VStack(alignment: .leading, spacing: Theme.Space.xs) {
            HStack(spacing: Theme.Space.s) {
                Label(inspection == nil ? tr("Latest reading") : tr("Selected time"),
                      systemImage: inspection == nil ? "dot.radiowaves.left.and.right" : "scope")
                    .foregroundStyle(inspection == nil ? Theme.textSecondary : Theme.accent)
                if let time {
                    Text(time.text(date: .omitted, time: .standard)).font(Theme.secondary.monospacedDigit())
                        .foregroundStyle(Theme.textPrimary).accessibilityIdentifier("performance.timeline.time")
                }
                Spacer(minLength: Theme.Space.xs)
                if inspection != nil {
                    Button(tr("Return to latest")) { inspection = nil }
                        .buttonStyle(PillButtonStyle(.inline)).controlSize(.small)
                        .help(tr("Return to latest")).accessibilityIdentifier("performance.timeline.live")
                }
                stepButton(false, window: window)
                stepButton(true, window: window)
            }
            .font(Theme.label)
            if inspection != nil && !hasReadings {
                Text(tr("No sample at this time")).font(Theme.caption).foregroundStyle(Theme.caution)
                    .accessibilityIdentifier("performance.timeline.gap")
            }
        }
    }

    private func metric(_ name: String, value: String, color: Color, id: String) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            HStack(spacing: 5) {
                Circle().fill(color).frame(width: 7, height: 7).accessibilityHidden(true)
                Text(name).font(Theme.label).foregroundStyle(Theme.textSecondary)
            }
            Text(value).font(Theme.figure(.large)).foregroundStyle(value == "—" ? Theme.textTertiary : Theme.textPrimary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("performance.timeline." + id)
    }

    private func stepButton(_ forward: Bool, window: PerformanceTimelineWindow) -> some View {
        let next = adjacent(forward, in: window)
        let label = forward ? tr("Next reading") : tr("Previous reading")
        return Button { if let next { inspect(next.time, window: window) } } label: {
            Image(systemName: forward ? "chevron.right" : "chevron.left")
        }
        .buttonStyle(PillButtonStyle(.secondary)).controlSize(.small).disabled(next == nil)
        .help(label).accessibilityLabel(label)
        .accessibilityIdentifier(forward ? "performance.timeline.next" : "performance.timeline.previous")
    }

    private func adjacent(_ forward: Bool, in window: PerformanceTimelineWindow) -> HistoryPoint? {
        guard let time = inspection?.time ?? window.latest?.time else { return nil }
        return window.adjacent(to: time, forward: forward)
    }

    private func inspect(_ target: Date, window: PerformanceTimelineWindow, eventID: UUID? = nil) {
        let time = min(window.domain.upperBound, max(window.domain.lowerBound, target))
        let selected = window.sample(near: time)?.time ?? time
        if let inspection, inspection.time == selected && inspection.eventID == eventID { return }
        if inspection == nil {
            inspection = TimelineInspection(history: history, events: events, end: now, time: selected, eventID: eventID)
        } else {
            inspection?.time = selected
            inspection?.eventID = eventID
        }
    }

    private func temperature(_ c: Double) -> Double { fahrenheit ? c * 9 / 5 + 32 : c }
    private func sensorText(_ value: Double?) -> String {
        tempText(value.flatMap { $0.isFinite ? $0 : nil }, fahrenheit: fahrenheit)
    }

    private func temperatureChart(_ window: PerformanceTimelineWindow, cpu: [HistoryChartSample],
                                  gpu: [HistoryChartSample], selected: HistoryPoint?) -> some View {
        let low = min(30, min(cpu.lazy.map(\.value).min() ?? 30, gpu.lazy.map(\.value).min() ?? 30) - 5)
        let high = max(100, max(cpu.lazy.map(\.value).max() ?? 100, gpu.lazy.map(\.value).max() ?? 100) + 5)
        return Chart {
            TemperatureSeriesMarks(cpu: cpu, gpu: gpu, unit: fahrenheit ? "°F" : "°C", temperature: temperature)
            eventMarks(window)
            if let inspection {
                cursorMark(inspection.time)
                if let selected {
                    forTemperaturePoint(selected.cpu, at: selected.time, color: Theme.caution)
                    forTemperaturePoint(selected.gpu, at: selected.time, color: gpuColor)
                }
            }
        }
        .chartXScale(domain: window.domain)
        .chartYScale(domain: temperature(low)...temperature(high))
        .chartYAxis { AxisMarks(values: .automatic(desiredCount: 3)) { v in
            AxisGridLine().foregroundStyle(Theme.hairline); AxisValueLabel { axisLabel(v.as(Double.self)) }
        } }
        .chartYAxisLabel(fahrenheit ? "°F" : "°C")
        .chartXAxis(.hidden)
        .chartLegend(.hidden)
        .chartForegroundStyleScale(["CPU": Theme.caution, "GPU": gpuColor])
        .chartOverlay { proxy in plotInput(proxy, window: window, name: tr("Temperature"), id: "temperature-plot",
                                         empty: cpu.isEmpty && gpu.isEmpty ? tr("Waiting for temperature readings…") : nil) }
        .frame(height: 99)
        .accessibilityLabel(tr("Temperature"))
    }

    @ChartContentBuilder
    private func forTemperaturePoint(_ value: Double?, at time: Date, color: Color) -> some ChartContent {
        if let value, value.isFinite {
            PointMark(x: .value("Time", time), y: .value("Temperature", temperature(value)))
                .symbolSize(35).foregroundStyle(color)
        }
    }

    private func loadChart(_ window: PerformanceTimelineWindow, samples: [HistoryChartSample],
                           selected: HistoryPoint?) -> some View {
        let top = max(2, (samples.lazy.map(\.value).max() ?? 0) * 1.15)
        return Chart {
            ForEach(samples) { sample in
                let x = PlottableValue.value("Time", sample.time)
                let y = PlottableValue.value("Load", sample.value)
                if sample.isolated {
                    PointMark(x: x, y: y).symbolSize(22).foregroundStyle(Theme.accent)
                } else {
                    AreaMark(x: x, y: y, series: .value("Segment", sample.segment))
                        .foregroundStyle(LinearGradient(colors: [Theme.accent.opacity(0.30), Theme.accent.opacity(0.02)], startPoint: .top, endPoint: .bottom))
                    LineMark(x: x, y: y, series: .value("Segment", sample.segment)).foregroundStyle(Theme.accent)
                }
            }
            RuleMark(y: .value("Load", 1)).foregroundStyle(Theme.border).lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 3]))
                .annotation(position: .top, alignment: .leading, spacing: 1) {
                    Text(tr("all cores busy")).font(Theme.caption).foregroundStyle(Theme.textTertiary)
                }
            eventMarks(window)
            if let inspection {
                cursorMark(inspection.time)
                if let selected, let load = selected.timelineLoad {
                    PointMark(x: .value("Time", selected.time), y: .value("Load", load)).symbolSize(35).foregroundStyle(Theme.accent)
                }
            }
        }
        .chartXScale(domain: window.domain)
        .chartYScale(domain: 0...top)
        .chartYAxis { AxisMarks(values: top > 4 ? [0, (top * 0.9).rounded(.down)] : [0, 1, 2]) { v in
            AxisGridLine().foregroundStyle(Theme.hairline); AxisValueLabel { axisLabel(v.as(Double.self)) }
        } }
        .chartYAxisLabel(tr("load per core"))
        .chartXAxis { AxisMarks(values: window.tickDates(for: span)) { v in
            AxisGridLine().foregroundStyle(Theme.hairline)
            AxisValueLabel {
                if let date = v.as(Date.self) {
                    Text(date.text(date: .omitted, time: span == .oneMinute ? .standard : .shortened))
                        .font(Theme.caption).foregroundStyle(Theme.textTertiary)
                }
            }
        } }
        .chartOverlay { proxy in plotInput(proxy, window: window, name: tr("load per core"), id: "load-plot",
                                         empty: samples.isEmpty ? tr("Waiting for load readings…") : nil) }
        .frame(height: 85)
        .accessibilityLabel(tr("load per core"))
    }

    @ChartContentBuilder
    private func eventMarks(_ window: PerformanceTimelineWindow) -> some ChartContent {
        ForEach(window.events) { e in
            RuleMark(x: .value("Time", e.time)).foregroundStyle(Theme.border).lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 3]))
        }
    }

    private func cursorMark(_ time: Date) -> some ChartContent {
        RuleMark(x: .value("Time", time)).foregroundStyle(Theme.textSecondary).lineStyle(StrokeStyle(lineWidth: 1))
    }

    private func plotInput(_ proxy: ChartProxy, window: PerformanceTimelineWindow, name: String,
                           id: String, empty: String?) -> some View {
        GeometryReader { geometry in
            let bounds = geometry[proxy.plotAreaFrame]
            ZStack {
                if let empty { Text(empty).font(Theme.caption).foregroundStyle(Theme.textTertiary).allowsHitTesting(false) }
                if !window.history.isEmpty {
                    let time = inspection?.time ?? window.latest?.time
                    TimelinePlotInput(label: name, hint: tr("Click or drag to inspect. Use the arrow keys to step between readings."),
                                      identifier: "performance.timeline." + id,
                                      position: time.map { CGFloat($0.timeIntervalSince(window.domain.lowerBound) / span.duration) },
                                      timeDescription: time?.text(date: .omitted, time: .standard) ?? "—", inspect: { fraction in
                        guard let time: Date = proxy.value(atX: fraction * bounds.width) else { return }
                        inspect(time, window: window)
                    }, step: { forward in
                        guard let next = adjacent(forward, in: window) else { return false }
                        inspect(next.time, window: window)
                        return true
                    }, resume: { inspection = nil })
                }
            }
            .frame(width: max(0, bounds.width), height: max(0, bounds.height))
            .position(x: bounds.midX, y: bounds.midY)
        }
    }

    @ViewBuilder
    private func peakLinks(_ window: PerformanceTimelineWindow) -> some View {
        let heat = window.peak(.temperature)
        let load = window.peak(.load)
        if heat != nil || load != nil {
            HStack(spacing: Theme.Space.s) {
                Text(tr("Peaks in range")).font(Theme.label).foregroundStyle(Theme.textSecondary)
                if let heat {
                    Button { inspect(heat.time, window: window) } label: {
                        Label(sensorText(heat.value), systemImage: "thermometer.medium")
                    }
                    .buttonStyle(PillButtonStyle(.secondary)).controlSize(.small)
                    .help(tr("Show peak CPU/GPU temperature"))
                    .accessibilityLabel(tr("Show peak CPU/GPU temperature") + " " + sensorText(heat.value))
                    .accessibilityIdentifier("performance.timeline.peak-temperature")
                }
                if let load {
                    let value = String(format: "%.2f×", load.value)
                    Button { inspect(load.time, window: window) } label: {
                        Label(value, systemImage: "cpu")
                    }
                    .buttonStyle(PillButtonStyle(.secondary)).controlSize(.small)
                    .help(tr("Show peak load per core"))
                    .accessibilityLabel(tr("Show peak load per core") + " " + value)
                    .accessibilityIdentifier("performance.timeline.peak-load")
                }
            }
        }
    }

    private func eventList(_ window: PerformanceTimelineWindow) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            HStack(spacing: Theme.Space.s) {
                Text(tr("Events in this range")).font(Theme.label).foregroundStyle(Theme.textSecondary)
                Spacer()
                if window.events.count > 2 {
                    Button(showingAllEvents ? tr("Show fewer") : tr("Show all %1$@", String(window.events.count))) {
                        showingAllEvents.toggle()
                    }
                    .buttonStyle(PillButtonStyle(.inline)).controlSize(.small)
                    .accessibilityIdentifier("performance.timeline.more-events")
                }
            }
            ForEach(window.events.suffix(showingAllEvents ? window.events.count : 2).reversed()) { event in
                Button { inspect(event.time, window: window, eventID: event.id) } label: {
                    HStack(spacing: Theme.Space.s) {
                        Image(systemName: event.symbol).foregroundStyle(color(event.kind)).frame(width: 16)
                        Text(event.time.text(date: .omitted, time: .standard)).font(Theme.caption.monospacedDigit())
                        Text(event.text).font(Theme.secondary).lineLimit(2)
                        Spacer(minLength: Theme.Space.xs)
                        Image(systemName: "scope").foregroundStyle(Theme.textTertiary)
                    }
                    .foregroundStyle(Theme.textSecondary).padding(.vertical, 4).padding(.horizontal, Theme.Space.s)
                    .background(RoundedRectangle(cornerRadius: 5).fill(inspection?.eventID == event.id ? Theme.accent.opacity(0.12) : .clear))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).help(tr("Inspect this event on the timeline"))
                .accessibilityIdentifier("performance.timeline.event")
            }
        }
    }

    private func axisLabel(_ value: Double?) -> some View {
        Text(value.map { String(format: "%.0f", $0) } ?? "").font(Theme.caption.monospacedDigit()).foregroundStyle(Theme.textTertiary)
            .frame(width: 28, alignment: .leading)
    }

    private func color(_ kind: TimelineEvents.Event.Kind) -> Color {
        switch kind {
        case .busy: return Theme.caution
        case .calm: return Theme.good
        case .operation: return Theme.accent
        }
    }
}
