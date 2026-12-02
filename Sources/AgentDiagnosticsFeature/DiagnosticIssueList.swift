import AgentDoctor
import SwiftUI
import ThermoL10n
import ThermoUI

/// Count one affected item once, even when several checks explain its condition.
/// Unattached findings have their own report-scoped identity.
struct DiagnosticIssue: Identifiable {
    enum ID: Hashable, Identifiable {
        case item(String)
        case finding(Date, Int)
        var id: Self { self }
    }
    let id: ID
    let severity: Severity
    let area: Area
    let name: String
    let message: String
    let item: AgentItem?
    let finding: Finding?

    static func issues(in report: DoctorReport) -> [Self] {
        let items = Set(report.items.map(\.id))
        let attached = Dictionary(grouping: report.findings.filter { $0.item != nil }, by: \.item)
        var issues: [Self] = []
        for var item in report.items {
            let findings = attached[item.id] ?? []
            let worst = findings.min { $0.severity < $1.severity }
            guard let severity = [item.severity, worst?.severity].compactMap({ $0 }).min(), severity != .info else { continue }
            item.severity = severity
            issues.append(.init(id: .item(item.id), severity: severity, area: item.area, name: item.name,
                                message: worst?.message ?? item.detail, item: item, finding: nil))
        }
        for (offset, finding) in report.findings.enumerated() where finding.severity != .info {
            if let linked = finding.item, items.contains(linked) { continue }
            issues.append(.init(id: .finding(report.generated, offset), severity: finding.severity, area: finding.area,
                                name: finding.subject, message: finding.message, item: nil, finding: finding))
        }
        return issues.sorted {
            if $0.severity != $1.severity { return $0.severity < $1.severity }
            if $0.area != $1.area { return $0.area.rawValue < $1.area.rawValue }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    func matches(severity selectedSeverity: Severity?, area selectedArea: Area?) -> Bool {
        (selectedSeverity == nil || severity == selectedSeverity) && (selectedArea == nil || area == selectedArea)
    }
}

struct DiagnosticIssueList: View {
    @ObservedObject var scanner: AgentScanner
    let issues: [DiagnosticIssue]
    @State private var severity: Severity?
    @State private var area: Area?
    @State private var selected: DiagnosticIssue.ID?
    @State private var limit = 5

    var body: some View {
        let matches = issues.filter { $0.matches(severity: severity, area: area) }
        let names = Dictionary(grouping: matches, by: \.name)
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            SectionHeader(title: tr("Needs attention")) {
                Text(String(matches.count)).font(Theme.caption.monospacedDigit()).foregroundStyle(Theme.textSecondary)
            }
            HStack(spacing: Theme.Space.s) {
                Picker(tr("Severity"), selection: $severity) {
                    Text(tr("All severities")).tag(nil as Severity?)
                    ForEach([Severity.error, .warning], id: \.self) { level in
                        Text(AgentStyle.label(level)).tag(Optional(level))
                    }
                }.labelsHidden().fixedSize().accessibilityLabel(tr("Severity"))
                Picker(tr("Categories"), selection: $area) {
                    Text(tr("All categories")).tag(nil as Area?)
                    ForEach(Area.allCases.filter { candidate in area == candidate || issues.contains { $0.area == candidate } }, id: \.self) { option in
                        Text(AgentStyle.title(option)).tag(Optional(option))
                    }
                }.labelsHidden().fixedSize().accessibilityLabel(tr("Categories"))
            }.controlSize(.small)
            InspectorPanel {
                if matches.isEmpty {
                    HStack {
                        Text(tr("No matching items")).font(Theme.secondary)
                        Spacer()
                        Button(tr("Clear filters")) { severity = nil; area = nil }.buttonStyle(.link)
                    }.padding(Theme.Space.m)
                }
                ForEach(Array(matches.prefix(limit).enumerated()), id: \.element.id) { i, issue in
                    if i > 0 { InspectorDivider(inset: 46) }
                    Button { selected = issue.id } label: {
                        HStack(alignment: .top, spacing: Theme.Space.m) {
                            Image(systemName: AgentStyle.symbol(issue.severity)).foregroundStyle(severityColor(issue.severity))
                                .accessibilityLabel(AgentStyle.label(issue.severity))
                            VStack(alignment: .leading, spacing: 3) {
                                Text(issue.name).font(Theme.rowTitle).foregroundStyle(Theme.textPrimary)
                                Text(findingSentence(issue.message)).font(Theme.secondary).foregroundStyle(Theme.textSecondary).lineLimit(2)
                                if names[issue.name, default: []].count > 1, let source = issue.item?.source ?? issue.finding?.source {
                                    Text(source).font(Theme.mono).foregroundStyle(Theme.textTertiary)
                                        .lineLimit(1).truncationMode(.middle)
                                }
                            }
                            Spacer(minLength: 4)
                            Text(AgentStyle.title(issue.area)).font(Theme.caption).foregroundStyle(Theme.textTertiary)
                            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(Theme.textTertiary)
                        }
                        .padding(Theme.Space.m).contentShape(Rectangle()).hoverHighlight()
                    }.buttonStyle(.plain)
                }
                if matches.count > limit {
                    InspectorDivider()
                    Button(tr("Show more")) { limit += 10 }.buttonStyle(.link).padding(Theme.Space.m)
                }
            }
        }
        .onChange(of: severity) { _ in limit = 5 }
        .onChange(of: area) { _ in limit = 5 }
        .sheet(item: $selected) { selection in
            DiagnosticIssueInspector(scanner: scanner, selection: selection, close: { selected = nil })
        }
    }
}

private struct DiagnosticIssueInspector: View {
    @ObservedObject var scanner: AgentScanner
    let selection: DiagnosticIssue.ID
    let close: () -> Void

    var body: some View {
        let current = scanner.report.flatMap { report in
            DiagnosticIssue.issues(in: report).first { $0.id == selection }
        }
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            if let issue = current {
                Text(AgentStyle.title(issue.area)).font(Theme.sectionTitle).foregroundStyle(Theme.textSecondary)
                ScrollView {
                    if let item = issue.item {
                        ProblemCard(scanner: scanner, item: item, showingDetails: true)
                    } else if let finding = issue.finding {
                        VStack(alignment: .leading, spacing: Theme.Space.m) {
                            Label(issue.name, systemImage: AgentStyle.symbol(issue.severity)).font(Theme.heading)
                            Text(findingSentence(finding.message)).font(Theme.body)
                            if let advice = finding.fix { Text(tr("Suggestion: %1$@", advice)).font(Theme.secondary) }
                            if let source = finding.source { Text(source).font(Theme.mono).foregroundStyle(Theme.textSecondary) }
                        }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                    }
                }
            } else {
                Text(tr("This issue is no longer in the latest check.")).font(Theme.body)
            }
            HStack {
                Spacer()
                Button(tr("Close"), action: close).keyboardShortcut(.cancelAction)
            }
        }
        .padding(Theme.Space.l).frame(minWidth: 485, idealWidth: 545, minHeight: 250, idealHeight: 390)
        .background(Theme.canvas)
    }
}
