import AgentDoctor
import AppKit
import CleanKit
import SwiftUI
import ThermoL10n
import ThermoUI

enum TrafficText {
    static func rate(_ bytes: Double?) -> String { bytes.map { ByteFormat.string(Int64(max(0, $0))) + "/s" } ?? "—" }
    static func size(_ bytes: UInt64) -> String { ByteFormat.string(Int64(clamping: bytes)) }
}

/// Who uses the network now, and which ports are open on this Mac.
struct NetworkPage: View {
    @ObservedObject var model: NetworkModel
    @Binding var tab: NetworkTab

    var body: some View {
        WindowPage(title: tr("Network activity"), subtitle: tr("Which programs use the network, and which ports are open on this Mac.")) {
            ThermoTabs(selection: $tab, options: NetworkTab.allCases.map { ($0, $0.title) }, size: .navigation, label: tr("Show"))
            switch tab {
            case .programs: TrafficSection(model: model)
            case .ports: PortsSection(model: model)
            }
        }
        // Both tabs keep the count going, so the totals cover the whole visit.
        .samplingWhileVisible { owner, active in model.setVisible(active, owner: owner) }
        .onDisappear { model.pageClosed() }
    }
}

/// An app's icon, or the terminal glyph the CPU page uses for command-line programs.
private struct ProgramIcon: View {
    let app: String?
    var body: some View {
        if let app {
            Image(nsImage: NSWorkspace.shared.icon(forFile: app)).resizable().frame(width: 20, height: 20).accessibilityHidden(true)
        } else {
            Image(systemName: "terminal").font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.textSecondary)
                .frame(width: 20, height: 20)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.white.opacity(0.07)))
                .accessibilityHidden(true)
        }
    }
}

private func copy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

// MARK: - Programs

enum TrafficSort: String, CaseIterable, Identifiable {
    case speed, total, name
    var id: String { rawValue }
    var title: String {
        switch self {
        case .speed: return tr("Speed")
        case .total: return tr("Total")
        case .name: return tr("Name")
        }
    }

    func ordered(_ programs: [TrafficProgram], search: String) -> [TrafficProgram] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return programs.filter { program in
            query.isEmpty || program.name.localizedCaseInsensitiveContains(query) || program.processes.contains {
                String($0.pid) == query || $0.label.localizedCaseInsensitiveContains(query) || $0.folder?.localizedCaseInsensitiveContains(query) == true
            }
        }.sorted { a, b in
            switch self {
            case .speed where a.rate != b.rate: return a.rate > b.rate
            case .speed, .total: if a.total != b.total { return a.total > b.total }
            case .name: break
            }
            let order = a.name.localizedStandardCompare(b.name)
            return order == .orderedSame ? a.id < b.id : order == .orderedAscending
        }
    }
}

private struct TrafficSection: View {
    @ObservedObject var model: NetworkModel
    @AppStorage("networkPage.sort") private var sort = TrafficSort.speed
    @State private var search = ""
    @State private var expanded = Set<String>()
    @State private var showAll = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let shortList = 20
    private static let rateWidth: CGFloat = 84
    private static let totalWidth: CGFloat = 76

    var body: some View {
        if model.trafficFailed {
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                NoticeBanner(text: tr("Per-program traffic is not available: macOS's nettop tool did not answer or its output could not be read."))
                Button(tr("Try again")) { model.retryTraffic() }.buttonStyle(PillButtonStyle()).controlSize(.small)
            }
        }
        if let traffic = model.traffic {
            summary(traffic)
            programs(traffic)
        } else if !model.trafficFailed {
            SkeletonList(rows: 6)
        }
    }

    private func summary(_ traffic: TrafficSnapshot) -> some View {
        InspectorPanel {
            HStack(alignment: .top, spacing: Theme.Space.l) {
                Metric(label: tr("Downloading now"), value: TrafficText.rate(traffic.inRate))
                Metric(label: tr("Uploading now"), value: TrafficText.rate(traffic.outRate))
                Metric(label: tr("Downloaded since opening"), value: TrafficText.size(traffic.bytesIn))
                Metric(label: tr("Uploaded since opening"), value: TrafficText.size(traffic.bytesOut))
            }
            .padding(Theme.Space.l)
        }
    }

    private func programs(_ traffic: TrafficSnapshot) -> some View {
        let matching = sort.ordered(traffic.programs, search: search)
        let list = showAll || !search.isEmpty ? matching : Array(matching.prefix(Self.shortList))
        return VStack(alignment: .leading, spacing: Theme.Space.s) {
            SectionHeader(title: tr("Traffic by program")) {
                HStack(spacing: Theme.Space.s) {
                    ThermoTabs(selection: $sort, options: TrafficSort.allCases.map { ($0, $0.title) }, size: .small, label: tr("Sort programs"))
                    InfoButton(text: tr("Read from macOS every 2 seconds while this page is visible; nothing is counted while it is hidden. Traffic that stays inside this Mac is left out. With a VPN, the same data can appear under both the app and the VPN."))
                }
            }
            SearchField(text: $search, prompt: tr("Search program, project or PID"))
            if list.isEmpty {
                InspectorPanel {
                    if search.isEmpty { EmptyState(symbol: "network.slash", title: tr("No program is using the network")) }
                    else { EmptyState(symbol: "magnifyingglass", title: tr("No matching items")) }
                }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    columns
                    ForEach(list) { program in
                        InspectorDivider(inset: Theme.Space.l)
                        row(program)
                    }
                    if list.count < matching.count {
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

    private var columns: some View {
        HStack(spacing: Theme.Space.m) {
            Text(tr("Program")).frame(maxWidth: .infinity, alignment: .leading)
            Text(tr("Download")).frame(width: Self.rateWidth, alignment: .trailing)
            Text(tr("Upload")).frame(width: Self.rateWidth, alignment: .trailing)
            Text(tr("Total")).frame(width: Self.totalWidth, alignment: .trailing)
        }
        .font(Theme.label).foregroundStyle(Theme.textTertiary)
        .padding(.horizontal, Theme.Space.l).padding(.vertical, Theme.Space.s)
        .accessibilityHidden(true)
    }

    private func figures(inRate: Double?, outRate: Double?, total: UInt64, font: Font) -> some View {
        Group {
            Text(TrafficText.rate(inRate)).foregroundStyle((inRate ?? 0) < 1 ? Theme.textTertiary : Theme.textPrimary)
                .frame(width: Self.rateWidth, alignment: .trailing)
                .accessibilityLabel(tr("Download %1$@", TrafficText.rate(inRate)))
            Text(TrafficText.rate(outRate)).foregroundStyle((outRate ?? 0) < 1 ? Theme.textTertiary : Theme.textPrimary)
                .frame(width: Self.rateWidth, alignment: .trailing)
                .accessibilityLabel(tr("Upload %1$@", TrafficText.rate(outRate)))
            Text(TrafficText.size(total)).foregroundStyle(total == 0 ? Theme.textTertiary : Theme.textSecondary)
                .frame(width: Self.totalWidth, alignment: .trailing)
                .accessibilityLabel(tr("Total %1$@", TrafficText.size(total)))
        }
        .font(font).lineLimit(1)
    }

    private func toggle(_ id: String) {
        withAnimation(Theme.standard.unlessReduced(reduceMotion)) {
            if expanded.remove(id) == nil { expanded.insert(id) }
        }
    }

    private func row(_ program: TrafficProgram) -> some View {
        let open = expanded.contains(program.id)
        return VStack(alignment: .leading, spacing: Theme.Space.s) {
            HStack(spacing: Theme.Space.m) {
                HStack(spacing: Theme.Space.s) {
                    DisclosureChevron(expanded: open)
                    ProgramIcon(app: program.app)
                    Text(program.name).font(Theme.rowTitle).foregroundStyle(Theme.textPrimary).lineLimit(1)
                    if program.processes.count > 1 {
                        Text(verbatim: "×\(program.processes.count)").font(Theme.caption.monospacedDigit()).foregroundStyle(Theme.textTertiary)
                    } else if program.processes.isEmpty {
                        Text(tr("Exited")).font(Theme.caption).foregroundStyle(Theme.textTertiary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                figures(inRate: program.inRate, outRate: program.outRate, total: program.total, font: Theme.figure(.row, weight: .medium))
            }
            .contentShape(Rectangle())
            .onTapGesture { toggle(program.id) }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { toggle(program.id) }
            .accessibilityValue(open ? tr("Expanded") : tr("Collapsed"))
            if open { details(program) }
        }
        .padding(.horizontal, Theme.Space.l).padding(.vertical, Theme.Space.s)
        .hoverHighlight()
    }

    private func details(_ program: TrafficProgram) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            ForEach(program.processes.prefix(30)) { process in
                HStack(spacing: Theme.Space.m) {
                    HStack(spacing: Theme.Space.s) {
                        Text(verbatim: "PID \(process.pid) · \(process.label)").foregroundStyle(Theme.textSecondary).layoutPriority(1)
                        if let folder = process.folder {
                            Text(folder).font(Theme.mono).foregroundStyle(Theme.textTertiary).truncationMode(.middle).help(folder)
                        }
                    }
                    .font(Theme.caption).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                    figures(inRate: process.inRate, outRate: process.outRate, total: process.bytesIn &+ process.bytesOut, font: Theme.caption.monospacedDigit())
                }
                .frame(minHeight: 20)
                .accessibilityElement(children: .combine)
                .contextMenu { Button(tr("Copy PID")) { copy(String(process.pid)) } }
            }
            if program.processes.count > 30 {
                Text(tr("%1$@ more processes", String(program.processes.count - 30))).font(Theme.caption).foregroundStyle(Theme.textTertiary)
            }
            if program.endedCount > 0 {
                Text(tr("Processes that have exited: %1$@, %2$@ in total", String(program.endedCount), TrafficText.size(program.endedIn &+ program.endedOut)))
                    .font(Theme.caption).foregroundStyle(Theme.textTertiary)
            }
        }
        .padding(.leading, 30)
        .transition(.opacity)
    }
}

// MARK: - Ports

private struct PortsSection: View {
    @ObservedObject var model: NetworkModel
    @State private var search = ""
    @State private var transport: ListeningSockets.Transport?
    @State private var confirming: ListeningPort?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            SectionHeader(title: tr("Open ports")) {
                HStack(spacing: Theme.Space.s) {
                    if let reading = model.ports {
                        Text(reading.sampled, style: .time).font(Theme.caption.monospacedDigit()).foregroundStyle(Theme.textTertiary)
                    }
                    InfoButton(text: tr("Ports held by your own processes, read again every 5 seconds while this tab is visible. Ports of system services and other users are not listed. “Reachable from the network” describes the address the program listens on; a firewall can still block it."))
                    Button { model.refreshPorts() } label: { Image(systemName: "arrow.clockwise").glyphTarget() }
                        .buttonStyle(.plain).foregroundStyle(Theme.textSecondary).disabled(model.readingPorts)
                        .help(tr("Refresh")).accessibilityLabel(tr("Refresh"))
                }
            }
            HStack(spacing: Theme.Space.s) {
                SearchField(text: $search, prompt: tr("Search port or program"))
                ThermoTabs(selection: $transport, options: [(nil, tr("All")), (.tcp, "TCP"), (.udp, "UDP")], size: .small, label: tr("Protocol"))
            }
            if let notice = model.notice { NoticeBanner(text: notice, dismiss: { model.notice = nil }) }
            if model.portsFailed { NoticeBanner(text: tr("The open ports could not be read. Thermo tries again in a few seconds.")) }
            if let reading = model.ports {
                if !reading.complete { NoticeBanner(text: tr("Part of the list could not be read, so a port may be missing.")) }
                list(reading)
            } else if !model.portsFailed {
                SkeletonList(rows: 6)
            }
        }
        .samplingWhileVisible { owner, active in model.setPortsVisible(active, owner: owner) }
        .sheet(item: $confirming) { port in
            ConfirmSheet(title: tr("End %1$@?", port.name),
                         summary: tr("The process is asked to stop (SIGTERM); if it is still running after 5 seconds it is forced to quit (SIGKILL). Unsaved work in it may be lost."),
                         destructive: true, heading: tr("What will run"),
                         lines: ["kill -TERM \(port.identity.pid)", tr("kill -KILL %1$@ if it does not stop", String(port.identity.pid))],
                         detailLines: confirmationDetails(port),
                         footnote: tr("Thermo never stops system processes, AI agent sessions or itself."),
                         confirmTitle: tr("End"), confirm: { confirming = nil; model.end(port) }, cancel: { confirming = nil })
        }
    }

    /// Every port that closes with the process, not only the one that was clicked.
    private func confirmationDetails(_ port: ListeningPort) -> [String] {
        let held = (model.ports?.ports ?? []).filter { $0.identity == port.identity }.map { "\($0.transport.rawValue) \($0.port)" }
        return [tr("Ports it holds: %1$@", held.joined(separator: ", ")), port.identity.executable] + (port.folder.map { [$0] } ?? [])
    }

    @ViewBuilder private func list(_ reading: PortReading) -> some View {
        let shown = reading.ports.filter { (transport == nil || $0.transport == transport) && $0.matches(search) }
        if shown.isEmpty {
            InspectorPanel {
                if reading.ports.isEmpty { EmptyState(symbol: "powerplug", title: tr("None of your programs is holding a port open")) }
                else { EmptyState(symbol: "magnifyingglass", title: tr("No matching ports")) }
            }
        } else {
            RowList(items: shown, inset: Theme.Space.l) { row($0) }
        }
    }

    private func row(_ port: ListeningPort) -> some View {
        HStack(spacing: Theme.Space.m) {
            VStack(alignment: .leading, spacing: 2) {
                // Verbatim: a port is an identifier, so no thousands separator.
                Text(verbatim: String(port.port)).font(Theme.figure(.large)).foregroundStyle(Theme.textPrimary)
                Text(port.transport.rawValue).font(Theme.caption).foregroundStyle(Theme.textTertiary)
            }
            .frame(width: 58, alignment: .leading)
            ProgramIcon(app: port.app)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: Theme.Space.xs) {
                    Text(port.name).font(Theme.rowTitle).foregroundStyle(Theme.textPrimary).lineLimit(1)
                    Text(verbatim: "PID \(port.identity.pid)").font(Theme.caption.monospacedDigit()).foregroundStyle(Theme.textTertiary).lineLimit(1)
                }
                if let folder = port.folder {
                    Text(folder).font(Theme.mono).foregroundStyle(Theme.textTertiary).lineLimit(1).truncationMode(.middle).help(folder)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            StatusTag(text: port.reachableFromNetwork ? tr("Reachable from the network") : tr("This Mac only"),
                      color: port.reachableFromNetwork ? Theme.caution : Theme.textSecondary)
                .help(port.endpoints.map(\.label).joined(separator: "\n"))
            actions(port)
        }
        .padding(.horizontal, Theme.Space.l).padding(.vertical, Theme.Space.s)
        .hoverHighlight()
        .contextMenu {
            if let address = port.address { Button(tr("Copy %1$@", address)) { copy(address) } }
            Button(tr("Copy port number")) { copy(String(port.port)) }
            Button(tr("Copy PID")) { copy(String(port.identity.pid)) }
            if port.endable { Button(tr("End %1$@…", port.name)) { confirming = port } }
        }
        .accessibilityElement(children: .contain)
    }

    private func actions(_ port: ListeningPort) -> some View {
        HStack(spacing: Theme.Space.xs) {
            Group {
                if let url = port.url {
                    Button(tr("Open")) { NSWorkspace.shared.open(url) }
                        .help(tr("Open %1$@ in the browser", url.absoluteString))
                        .accessibilityLabel(tr("Open %1$@ in the browser", url.absoluteString))
                } else { Color.clear }
            }
            .frame(width: 50, height: 24)
            Button(tr("Copy")) { copy(port.address ?? String(port.port)) }
                .help(tr("Copy %1$@", port.address ?? String(port.port)))
                .accessibilityLabel(tr("Copy %1$@", port.address ?? String(port.port)))
                .frame(width: 50)
            Group {
                if model.ending.contains(port.identity.pid) {
                    ProgressView().controlSize(.small).accessibilityLabel(tr("Ending %1$@", port.name))
                } else if port.endable {
                    Button(tr("End"), role: .destructive) { confirming = port }
                        .accessibilityLabel(tr("End %1$@…", port.name))
                } else {
                    Image(systemName: "lock").font(.system(size: 11)).foregroundStyle(Theme.textTertiary).glyphTarget()
                        .help(tr("System processes, apps, AI agent sessions and Thermo itself cannot be ended here."))
                        .accessibilityLabel(tr("System processes, apps, AI agent sessions and Thermo itself cannot be ended here."))
                }
            }
            .frame(width: 50, height: 24)
        }
        .buttonStyle(PillButtonStyle(.inline)).controlSize(.small)
    }
}
