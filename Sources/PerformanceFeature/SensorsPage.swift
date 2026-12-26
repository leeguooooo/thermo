import SystemServicesAPI
import ThermoUI
import CleanKit
import Charts
import SwiftUI
import ThermoKit
import ThermoL10n

struct SensorsPage: View {
    @ObservedObject var monitor: PerformanceModel
    @AppStorage(Settings.fahrenheit) private var fahrenheit = false

    @AppStorage(Settings.unnamedSensors) private var includeUnnamed = false
    @AppStorage("sensors.hottestFirst") private var hottestFirst = false
    @State private var search = ""
    @State private var ports: [PortStatus] = []
    @State private var drives: [DriveHealth] = []
    @State private var chip: ChipPower?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.windowSamplingActive) private var visible

    var body: some View {
        WindowPage(title: tr("Sensors"), subtitle: Sampler.machineName) {
            if let s = monitor.snapshot {
                let temperatures = TemperatureSections(s.temperatures, query: search, hottestFirst: hottestFirst)
                let power = s.power.filter { matches($0, category: tr("Power")) }
                let voltages = s.voltages.filter { matches($0, category: tr("Voltage")) }
                let currents = s.currents.filter { matches($0, category: tr("Current")) }
                let showBattery = s.battery != nil && BatteryDetails.matches(query: search)
                hero(temperatures)
                controls
                let showChip = chip != nil && ChipPowerSection.matches(search)
                if let chip, showChip { ChipPowerSection(power: chip) }
                if let battery = s.battery, showBattery {
                    BatteryDetails(battery: battery, fahrenheit: fahrenheit)
                }
                let showPorts = !ports.isEmpty && PortsSection.matches(search)
                if showPorts { PortsSection(ports: ports) }
                let showDrives = !drives.isEmpty && DriveHealthSection.matches(search)
                if showDrives { DriveHealthSection(drives: drives) }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 320), spacing: Theme.Space.l, alignment: .top)], alignment: .leading,
                          spacing: Theme.Space.l) {
                    ForEach(SensorGroup.allCases, id: \.self) { g in
                        if let rows = temperatures.matches[g] {
                            let hot = rows.lazy.map(\.value).filter(\.isFinite).max()
                            section(groupName(g), headline: tempText(hot, fahrenheit: fahrenheit), color: heatColor(hot),
                                    rows: rows.map { ($0.name, $0.key, tempText($0.value, fahrenheit: fahrenheit), heatColor($0.value)) })
                        }
                    }
                    electrical(tr("Power"), power, "%.2f W")
                    electrical(tr("Voltage"), voltages, "%.3f V")
                    electrical(tr("Current"), currents, "%.3f A")
                }
                if temperatures.matches.isEmpty && power.isEmpty && voltages.isEmpty && currents.isEmpty && !showBattery && !showPorts && !showDrives && !showChip {
                    InspectorPanel { EmptyState(symbol: "magnifyingglass", title: tr("No matching sensors")) }
                }
            } else {
                controls
                SkeletonList(rows: 6)
            }
        }
        .onAppear { monitor.showUnnamedSensors(includeUnnamed) }
        .onChange(of: includeUnnamed) { monitor.showUnnamedSensors($0) }
        .onDisappear { monitor.showUnnamedSensors(false) }
        .task(id: visible) { guard visible else { return }; await PortsSection.watch { if ports != $0 { ports = $0 } } }
        .task(id: visible) { guard visible else { return }; await ChipPowerSection.watch { chip = $0 } }
        // Wear changes over weeks: once per visit is enough.
        .task { drives = await Task.detached(priority: .utility) { DriveHealth.read() }.value }
    }

    /// The hottest sensor in large type, then the hottest reading of each group beside it.
    func hero(_ temperatures: TemperatureSections) -> some View {
        let hottest = temperatures.hottest
        let groups = SensorGroup.allCases.compactMap { group in
            temperatures.peaks[group].map { (groupName(group), $0) }
        }
        return InspectorPanel {
            HStack(alignment: .center, spacing: Theme.Space.xl) {
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    Text(tr("Hottest sensor")).font(Theme.label).foregroundStyle(Theme.textSecondary)
                    Text(tempText(hottest?.value, fahrenheit: fahrenheit)).font(Theme.figure(points: 44))
                        .foregroundStyle(hottest == nil ? Theme.textTertiary : heatColor(hottest?.value))
                        .contentTransition(.numericText())
                        .animation(Theme.gentle.unlessReduced(reduceMotion), value: hottest?.value)
                    if let hottest {
                        Text(hottest.name).font(Theme.secondary).foregroundStyle(Theme.textSecondary).lineLimit(1)
                    }
                }
                .frame(minWidth: 150, alignment: .leading)
                .accessibilityElement(children: .combine)
                Rectangle().fill(Theme.hairline).frame(width: 1, height: 56)
                // One row when it fits, otherwise even rows of three.
                let columns = groups.count <= 3 ? max(1, groups.count) : groups.count <= 6 ? (groups.count + 1) / 2 : 4
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Theme.Space.l, alignment: .leading), count: columns),
                          alignment: .leading, spacing: Theme.Space.m) {
                    ForEach(groups, id: \.0) { name, value in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(name).font(Theme.caption).foregroundStyle(Theme.textSecondary).lineLimit(1)
                            Text(tempText(value, fahrenheit: fahrenheit)).font(Theme.figure(.large))
                                .foregroundStyle(heatColor(value)).contentTransition(.numericText())
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .padding(Theme.Space.l)
        }
    }

    var controls: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Space.m) {
                sensorSearch.frame(minWidth: 188)
                filterOptions
            }
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                sensorSearch
                filterOptions
            }
        }
    }

    private var sensorSearch: some View {
        SearchField(text: $search, prompt: tr("Search sensors by name or key"))
    }

    private var filterOptions: some View {
        HStack(spacing: Theme.Space.m) {
            Picker(tr("Sort"), selection: $hottestFirst) {
                Text(tr("Name")).tag(false)
                Text(tr("Hottest first")).tag(true)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize().controlSize(.small).help(tr("Sort sensors"))
            Toggle(tr("Include unnamed sensors"), isOn: $includeUnnamed).toggleStyle(.switch).controlSize(.small)
                .font(Theme.secondary).foregroundStyle(Theme.textSecondary).fixedSize()
            Text(tr("Refresh: %1$@ s", String(format: "%g", monitor.interval)))
                .font(Theme.caption.monospacedDigit()).foregroundStyle(Theme.textTertiary).fixedSize()
        }
    }

    func matches(_ reading: Reading, category: String?) -> Bool {
        SensorSearch.matches(reading, query: search, category: category)
    }

    @ViewBuilder func electrical(_ title: String, _ rows: [Reading], _ f: String) -> some View {
        if !rows.isEmpty {
            section(title, headline: nil, color: Theme.textPrimary,
                    rows: rows.map { ($0.name, $0.key, String(format: f, $0.value), Theme.textPrimary) })
        }
    }

    func section(_ title: String, headline: String?, color: Color,
                 rows: [(String, String, String, Color)]) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            SectionHeader(title: title) {
                if let headline {
                    Text(headline).font(Theme.sectionTitle.monospacedDigit()).foregroundStyle(color)
                        .accessibilityLabel(tr("hottest") + " " + headline)
                }
            }
            InspectorPanel {
                ForEach(Array(rows.enumerated()), id: \.offset) { i, r in
                    if i > 0 { InspectorDivider(inset: Theme.Space.l) }
                    HStack(spacing: Theme.Space.s) {
                        Text(r.0).font(Theme.secondary).foregroundStyle(Theme.textPrimary).lineLimit(1).help(r.0)
                        Spacer(minLength: Theme.Space.xs)
                        if !r.1.hasPrefix("hid:") {
                            Text(r.1).font(Theme.mono).foregroundStyle(Theme.textTertiary)
                                .lineLimit(1).textSelection(.enabled)
                        }
                        Text(r.2).font(Theme.figure(.row)).foregroundStyle(r.3).contentTransition(.numericText())
                            .frame(width: 60, alignment: .trailing)
                    }
                    .padding(.horizontal, Theme.Space.l).padding(.vertical, Theme.Space.s)
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }
}

/// Builds both the unfiltered summary and the visible temperature sections from one sample.
struct TemperatureSections {
    private(set) var hottest: Reading?
    private(set) var peaks: [SensorGroup: Double] = [:]
    private(set) var matches: [SensorGroup: [Reading]] = [:]

    init(_ readings: [Reading], query: String, hottestFirst: Bool) {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        for reading in readings {
            if reading.value.isFinite {
                if reading.value > (hottest?.value ?? -.infinity) { hottest = reading }
                peaks[reading.group] = max(peaks[reading.group] ?? -.infinity, reading.value)
            }
            if query.isEmpty || SensorSearch.matches(reading, query: query) {
                matches[reading.group, default: []].append(reading)
            }
        }
        for group in Array(matches.keys) {
            matches[group]?.sort { lhs, rhs in
                if hottestFirst {
                    let left = lhs.value.isFinite ? lhs.value : -.infinity
                    let right = rhs.value.isFinite ? rhs.value : -.infinity
                    if left != right { return left > right }
                }
                let order = lhs.name.localizedStandardCompare(rhs.name)
                return order == .orderedSame ? lhs.key < rhs.key : order == .orderedAscending
            }
        }
    }
}

/// Search accepts displayed category names as well as hardware names and SMC keys.
enum SensorSearch {
    static func matches(_ reading: Reading, query: String, category: String? = nil) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || reading.name.localizedCaseInsensitiveContains(query)
            || reading.key.localizedCaseInsensitiveContains(query)
            || groupName(reading.group).localizedCaseInsensitiveContains(query)
            || category?.localizedCaseInsensitiveContains(query) == true
    }
}
