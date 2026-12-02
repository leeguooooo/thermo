import ModuleKernelCore
import ModuleHost
import ModuleKit
import SwiftUI
import ThermoL10n
import ThermoUI

enum FeatureListScope: CaseIterable {
    case all, enabled, disabled

    var title: String {
        switch self {
        case .all: return tr("All")
        case .enabled: return tr("Enabled")
        case .disabled: return tr("Disabled")
        }
    }
    func includes(_ status: ModuleCenter.FeatureSwitch) -> Bool {
        switch self { case .all: return true; case .enabled: return status.enabled; case .disabled: return !status.enabled }
    }
}

/// Kept by the window so Back returns to the same filtered list and inspected feature.
final class FeatureLibrarySelection: ObservableObject {
    @Published var query = ""
    @Published var market = false
    @Published var scope = FeatureListScope.all
    @Published var area: WorkspaceArea?
    @Published var inspectedID: String?
    @Published var compactDetail = false
}

struct FeatureCenterPage: View {
    @ObservedObject var center: ModuleCenter
    @ObservedObject var library: FeatureLibrarySelection
    @Binding var reviewFeatureID: String?
    @State private var showingRuntime = false

    var body: some View {
        GeometryReader { geometry in
            let split = geometry.size.width >= 735
            VStack(alignment: .leading, spacing: Theme.Space.l) {
                PageHeader(title: tr("Feature Center"), subtitle: nil) {
                    SetupShareControls(center: center)
                } below: {
                    ThermoTabs(selection: $library.market, options: [(false, tr("Installed features")), (true, tr("Module market"))],
                               size: .navigation, label: tr("Feature Center"))
                }
                if library.market {
                    ScrollView { ModuleMarketSection(model: ModuleMarketModel.shared(center)).padding(.bottom, Theme.Space.xl) }
                } else {
                    installedFeatures(split: split)
                }
            }
            .frame(maxWidth: Theme.pageWidth, maxHeight: .infinity, alignment: .topLeading)
            .padding(.horizontal, Theme.pagePadding).padding(.top, Theme.pageTop).padding(.bottom, Theme.Space.l)
            .frame(maxWidth: .infinity)
        }
        .onAppear { consumeReviewRequest() }
        .onChange(of: reviewFeatureID) { _ in consumeReviewRequest() }
    }

    private func consumeReviewRequest() {
        guard let id = reviewFeatureID else { return }
        reviewFeatureID = nil
        guard center.switches.contains(where: { $0.manifest.id == id }) else { return }
        library.market = false
        library.scope = .all
        library.area = nil
        library.query = ""
        library.inspectedID = id
        library.compactDetail = true
    }

    @ViewBuilder private func installedFeatures(split: Bool) -> some View {
        let switches = center.switches
        let terms = FeatureCatalogSearch.terms(library.query)
        let candidates = switches.filter { status in
            (library.area == nil || WorkspaceArea(module: status.manifest.id) == library.area)
                && FeatureCatalogSearch.matches(status.manifest, terms: terms, builtin: status.builtin)
        }
        let matches = candidates.filter(library.scope.includes)
        let groups = Dictionary(grouping: matches, by: { WorkspaceArea(module: $0.manifest.id) })
        let ordered = WorkspaceArea.allCases.flatMap { groups[$0] ?? [] }
        let inspected = switches.first { $0.manifest.id == library.inspectedID } ?? ordered.first
        let pages = Dictionary(grouping: center.navigationPages, by: { $0.module.id })
        let quickPages = pages.mapValues { FeatureCatalogSearch.launchPages($0, terms: terms) }
        if !split, library.compactDetail, let inspected {
            Button { library.compactDetail = false } label: { Label(tr("Back to features"), systemImage: "chevron.left") }
                .buttonStyle(PillButtonStyle(.inline)).accessibilityIdentifier("feature-detail-back")
            ScrollView { FeatureInspector(center: center, status: inspected, pages: pages[inspected.manifest.id] ?? []) }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: Theme.Space.m) {
                    SearchField(text: Binding(get: { library.query }, set: { library.query = $0; library.inspectedID = nil }), prompt: tr("Search installed features"))
                        .accessibilityIdentifier("module-center-search")
                    Menu {
                        Button(tr("All categories")) { library.area = nil; library.inspectedID = nil }
                        Divider()
                        ForEach(WorkspaceArea.allCases.filter { category in switches.contains { WorkspaceArea(module: $0.manifest.id) == category } }) { category in
                            Button { library.area = category; library.inspectedID = nil } label: {
                                Label(category.title, systemImage: library.area == category ? "checkmark" : category.symbol)
                            }
                        }
                    } label: { Label(library.area?.title ?? tr("All categories"), systemImage: "line.3.horizontal.decrease") }
                    .menuStyle(.borderlessButton).fixedSize().accessibilityIdentifier("feature-category")
                }
                HStack(spacing: Theme.Space.s) {
                    ThermoTabs(selection: Binding(get: { library.scope }, set: { library.scope = $0; library.inspectedID = nil }),
                               options: FeatureListScope.allCases.map { option in
                                   (option, option.title + " " + String(candidates.filter(option.includes).count))
                               }, size: .small, label: tr("Feature status"))
                    Spacer()
                    Button { showingRuntime.toggle() } label: { Image(systemName: "info.circle").frame(width: 24, height: 24) }
                        .buttonStyle(.plain).accessibilityLabel(tr("Runtime and access records")).help(tr("Runtime and access records"))
                        .popover(isPresented: $showingRuntime) { runtimeDetails }
                    if center.isOn(BuiltinModuleManifests.history.id) {
                        Button { MainWindow.show(.native(.init(BuiltinModuleManifests.history.id, "home"))) } label: {
                            Image(systemName: "clock.arrow.circlepath").frame(width: 24, height: 24)
                        }.buttonStyle(.plain).help(tr("All operation history")).accessibilityLabel(tr("All operation history"))
                    }
                }.foregroundStyle(Theme.textSecondary)
            }
            HStack(alignment: .top, spacing: Theme.Space.l) {
                ScrollViewReader { proxy in
                    ScrollView {
                        if matches.isEmpty {
                            VStack {
                                EmptyState(symbol: "magnifyingglass", title: tr("No matching items"))
                                Button(tr("Clear filters")) { library.query = ""; library.scope = .all; library.area = nil; library.inspectedID = nil }
                                    .buttonStyle(PillButtonStyle(.inline))
                            }.frame(maxWidth: .infinity)
                        } else {
                            LazyVStack(alignment: .leading, spacing: Theme.Space.m) {
                                ForEach(WorkspaceArea.allCases) { category in
                                    if let rows = groups[category] {
                                        VStack(alignment: .leading, spacing: 6) {
                                            HStack {
                                                Label(category.title, systemImage: category.symbol)
                                                    .font(Theme.sectionTitle).accessibilityAddTraits(.isHeader)
                                                Spacer()
                                                Text(String(rows.count)).font(Theme.caption.monospacedDigit()).foregroundStyle(Theme.textTertiary)
                                            }.padding(.horizontal, 3)
                                            VStack(spacing: 0) {
                                                ForEach(Array(rows.enumerated()), id: \.element.manifest.id) { index, status in
                                                    if index != 0 { InspectorDivider(inset: 42) }
                                                    featureRow(status, pages: quickPages[status.manifest.id] ?? [],
                                                               selected: split && inspected?.manifest.id == status.manifest.id)
                                                        .id(status.manifest.id)
                                                }
                                            }.glass()
                                        }
                                    }
                                }
                            }.padding(.vertical, 2)
                        }
                    }
                    .onAppear { if let id = library.inspectedID { proxy.scrollTo(id) } }
                    .onChange(of: library.inspectedID) { id in if let id { proxy.scrollTo(id) } }
                }.frame(maxWidth: .infinity, alignment: .leading)
                if split, let inspected {
                    ScrollView {
                        FeatureInspector(center: center, status: inspected, pages: pages[inspected.manifest.id] ?? [])
                    }
                    .id(inspected.manifest.id)
                    .frame(width: 272, alignment: .topLeading)
                }
            }
        }
    }

    private func featureRow(_ status: ModuleCenter.FeatureSwitch, pages: [ModuleCenter.NavigationPage], selected: Bool) -> some View {
        let id = status.manifest.id
        let manifest = status.manifest.localized(L10n.current.rawValue)
        let title = status.builtin ? tr(status.manifest.name) : manifest.name
        return HStack(spacing: 6) {
            Button {
                library.inspectedID = id
                library.compactDetail = true
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: manifest.symbol).font(.system(size: 14, weight: .medium))
                        .foregroundStyle(selected ? Theme.accent : Theme.textSecondary).frame(width: 22)
                    Text(title).font(Theme.rowTitle).foregroundStyle(Theme.textPrimary).lineLimit(2)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.textTertiary)
                }.padding(.vertical, 7).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityLabel(title + ", " + tr("Access and stop details"))
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("module-center-details-" + id)
            if status.enabled {
                FeatureOpenControl(id: id, pages: pages).controlSize(.small).fixedSize()
                    .accessibilityIdentifier("module-center-open-" + id)
            }
            Toggle("", isOn: Binding(get: { status.enabled }, set: { on in
                library.inspectedID = id
                center.setEnabled(id, on)
                if !on || center.switchIssues[id] != nil { library.compactDetail = true }
            }))
            .labelsHidden().toggleStyle(.switch).controlSize(.small).accessibilityLabel(title)
            .disabled(center.changing.contains(id)).accessibilityIdentifier("module-center-toggle-" + id)
        }
        .padding(.horizontal, 10).frame(minHeight: 41)
        .background(selected ? Theme.accent.opacity(0.12) : .clear)
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private var runtimeDetails: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            Text(tr("Runtime and access records")).font(Theme.heading)
            TimelineView(.periodic(from: .now, by: 3)) { _ in
                if let usage = ModuleUsage.read(getpid()) {
                    Text(tr("Built-in features run inside Thermo, which uses %1$@ of memory now. A single feature's share can't be measured.", ModuleUsageLine.memory(usage.footprintBytes)))
                        .accessibilityIdentifier("module-center-thermo-usage")
                }
            }
            Text(tr("Access records cover requests handled by module permissions. Other recorded changes appear in operation history."))
        }
        .font(Theme.secondary).fixedSize(horizontal: false, vertical: true)
        .padding(Theme.Space.l).frame(width: 295, alignment: .leading)
    }

}

/// One line of what the feature costs, sampled every few seconds while the page is open.
struct ModuleUsageLine:View {
    @ObservedObject var center:ModuleCenter
    let id:String
    let builtin:Bool
    let enabled:Bool
    var body:some View {
        if !enabled {
            label(.off)
        } else if builtin {
            label(.shared(thermo: nil))
        } else if center.statuses.first(where: { $0.manifest.id == id })?.pid != nil {
            TimelineView(.periodic(from: .now, by: 3)) { _ in
                label(center.usage(id, builtin: false))
            }
        } else {
            label(.notRunning)
        }
    }
    private func label(_ usage: ModuleCenter.Usage) -> some View {
        Text(Self.text(usage))
            .font(Theme.caption).foregroundStyle(Theme.textTertiary)
            .accessibilityIdentifier("module-center-usage-" + id)
    }
    static func memory(_ bytes:UInt64)->String {ByteCountFormatter.string(fromByteCount:Int64(clamping:bytes),countStyle:.memory)}
    static func text(_ usage:ModuleCenter.Usage)->String {
        switch usage {
        case .off: return tr("Off: uses no memory or energy.")
        case .notRunning: return tr("Not running now: uses no memory or energy.")
        case .shared:
            // Thermo's own total is shown once above the list.
            return tr("Runs inside Thermo's process.")
        case .process(let usage):
            let cpu=String(format:"%.1f",usage.cpuSeconds)
            guard usage.energyJoules > 0 else {
                return tr("Own process: memory %1$@, CPU %2$@ s since start; energy not reported by the system.",memory(usage.footprintBytes),cpu)
            }
            return tr("Own process: memory %1$@, CPU %2$@ s, energy %3$@ J since start.",memory(usage.footprintBytes),cpu,String(format:"%.1f",usage.energyJoules))
        }
    }
}

struct ModuleCapabilityDetails:View {
    let manifest:ModuleManifest
    let builtin:Bool
    var body:some View {
        VStack(alignment:.leading,spacing:Theme.Space.s) {
            Text(tr(builtin ? "Built-in features share Thermo's system permissions.":"This isolated module is limited to its declared access."))
                .font(Theme.secondary).foregroundStyle(Theme.textSecondary)
            let systemAccess = builtin ? ShellNativeCatalog.catalog.permissionDescriptions(manifest.id) : []
            ForEach(systemAccess, id: \.self) { permission in
                Label(tr(permission), systemImage: "lock").font(Theme.secondary)
                    .foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            if manifest.capabilities.isEmpty && systemAccess.isEmpty {
                Text(tr("No separate module access is declared.")).font(Theme.secondary).foregroundStyle(Theme.textTertiary)
            }
            ForEach(Array(manifest.capabilities.enumerated()),id:\.offset){_,capability in
                HStack(alignment:.top,spacing:Theme.Space.m){
                    VStack(alignment:.leading,spacing:3){
                        Text(ModuleCapabilityText.title(capability.kind)).font(Theme.body)
                        if let scope=capability.scope{Text(scope).font(Theme.mono).textSelection(.enabled).lineLimit(2).truncationMode(.middle)}
                    }
                    Spacer()
                    if capability.kind.alwaysConfirmed{Text(tr("Confirmation required")).font(Theme.caption).foregroundStyle(Theme.caution)}
                }.foregroundStyle(Theme.textSecondary)
            }
        }.frame(maxWidth:.infinity,alignment:.leading)
    }
}

struct ModuleStopDetails:View {
    @ObservedObject var center:ModuleCenter
    let id:String
    let progress:ModuleCenter.StopProgress
    var body:some View {
        VStack(alignment:.leading,spacing:4){
            switch progress {
            case .waiting:
                Text(tr("Waiting for current work or the module process to finish.")).foregroundStyle(Theme.caution)
            case .refused:
                Text(tr("The feature could not be switched off.")).foregroundStyle(Theme.caution)
            case .nativeFinished:
                Label(tr("Entry points closed"),systemImage:"checkmark")
                Label(tr("Background work finished"),systemImage:"checkmark")
                FeatureStopChecklist(center:center,id:id)
            case .processExited:
                Label(tr("Entry points closed"),systemImage:"checkmark")
                Label(tr("Module process exited"),systemImage:"checkmark")
                Text(tr("The module's saved data has not been deleted."))
            }
        }.font(Theme.secondary).foregroundStyle(Theme.textSecondary).frame(maxWidth:.infinity,alignment:.leading)
    }
}

/// What switching a built-in feature off released, and the files it kept, each with a way to move it to the Trash.
struct FeatureStopChecklist:View {
    @ObservedObject var center:ModuleCenter
    let id:String
    @State private var items:[FeatureDataCleanup.Item]?
    @State private var result:FeatureDataCleanup.Result?
    @State private var confirming=false
    var body:some View {
        let footprint=BuiltinModuleFootprints.footprint(id)
        VStack(alignment:.leading,spacing:4){
            if footprint.globalShortcuts {Label(tr("Global shortcuts released"),systemImage:"checkmark")}
            Label(tr(footprint.loginItems ? "Login items removed":"No login items belong to this feature"),systemImage:"checkmark")
            Label(tr("Preferences are kept, so switching it on again restores your setup."),systemImage:"info.circle")
            if let items {
                if items.isEmpty {
                    Label(tr("No saved data left behind."),systemImage:"checkmark")
                } else {
                    Text(tr("Saved data kept on this Mac:"))
                    ForEach(items){item in
                        HStack{
                            Text(tr(item.data.title))
                            Text(ByteCountFormatter.string(fromByteCount:item.bytes,countStyle:.file)).foregroundStyle(Theme.textTertiary)
                            Spacer()
                        }.help(item.path)
                    }
                    if let result,!result.failed.isEmpty {
                        Text(tr("%1$@ items could not be moved to the Trash.",String(result.failed.count))).foregroundStyle(Theme.caution)
                    }
                    Button(tr("Move saved data to Trash…")){confirming=true}
                        .buttonStyle(PillButtonStyle()).controlSize(.small)
                        .disabled(center.isOn(id))
                        .accessibilityIdentifier("module-center-trash-data-"+id)
                }
                if let result,!result.moved.isEmpty {
                    Label(tr("Moved to Trash. Undo it from operation history."),systemImage:"trash")
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id:id){await reload()}
        .confirmationDialog(tr("Move this feature's saved data to the Trash?"),isPresented:$confirming){
            Button(tr("Move to Trash"),role:.destructive){
                guard let items,!center.isOn(id) else{return}
                let id=id
                Task{
                    let done=await Task.detached{FeatureDataCleanup.trash(id,items)}.value
                    result=done;await reload()
                }
            }
            Button(tr("Cancel"),role:.cancel){}
        } message:{
            Text(Self.trashMessage(items ?? []))
        }
    }
    static func trashMessage(_ items:[FeatureDataCleanup.Item])->String {
        let listed=items.map{tr($0.data.title)+" ("+ByteCountFormatter.string(fromByteCount:$0.bytes,countStyle:.file)+")"}.joined(separator:tr(", "))
        return tr("Moves %1$@ to the Trash. You can put it back from operation history. The feature starts empty the next time it is switched on.",listed)
    }
    private func reload()async {
        let id=id
        items=await Task.detached{FeatureDataCleanup.present(id)}.value
    }
}

private struct FeatureInspector: View {
    @ObservedObject var center: ModuleCenter
    let status: ModuleCenter.FeatureSwitch
    let pages: [ModuleCenter.NavigationPage]
    @State private var showRecords = false

    var body: some View {
        let id = status.manifest.id
        let manifest = status.manifest.localized(L10n.current.rawValue)
        let title = status.builtin ? tr(status.manifest.name) : manifest.name
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            HStack(alignment: .top) {
                IconTile(symbol: manifest.symbol, color: status.enabled ? Theme.accent : Theme.textSecondary, size: 38)
                Spacer()
                Label(status.enabled ? tr("On") : tr("Off"), systemImage: status.enabled ? "checkmark.circle.fill" : "circle")
                    .font(Theme.caption).foregroundStyle(status.enabled ? Theme.good : Theme.textSecondary)
            }
            Text(title).font(Theme.heading).accessibilityAddTraits(.isHeader)
            Text(status.builtin ? tr(status.manifest.summary) : manifest.summary)
                .font(Theme.secondary).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            if center.changing.contains(id) { Label(tr("stopping…"), systemImage: "hourglass").foregroundStyle(Theme.caution) }
            if let issue = center.switchIssues[id] ?? center.navigationIssue(id) {
                NoticeBanner(text: issue)
            }
            if status.enabled {
                if pages.isEmpty {
                    FeatureOpenControl(id: id, pages: []).controlSize(.small)
                } else {
                    Divider()
                    Text(tr("Pages in this feature")).font(Theme.sectionTitle)
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(pages) { page in
                            Button { MainWindow.show(page.target) } label: {
                                HStack(spacing: 7) {
                                    Image(systemName: page.symbol).frame(width: 17).foregroundStyle(Theme.textSecondary)
                                    Text(page.title).fixedSize(horizontal: false, vertical: true)
                                    Spacer(minLength: 4)
                                    Image(systemName: "arrow.right").font(Theme.caption).foregroundStyle(Theme.accent)
                                }
                                .padding(.horizontal, 5).frame(minHeight: 27).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).font(Theme.secondary).hoverHighlight(radius: 5)
                            .accessibilityLabel(tr("Open %@", page.title))
                            .accessibilityIdentifier("feature-inspector-page-" + page.id)
                        }
                    }
                }
            }
            Divider()
            Text(tr("Runtime and access records")).font(Theme.sectionTitle)
            ModuleUsageLine(center: center, id: id, builtin: status.builtin, enabled: status.enabled)
            ModuleCapabilityDetails(manifest: manifest, builtin: status.builtin)
            Button { showRecords = true } label: { Label(tr("Access records"), systemImage: "list.bullet.rectangle") }
                .buttonStyle(PillButtonStyle(.secondary)).controlSize(.small)
                .accessibilityIdentifier("module-center-activity-" + id)
            if let progress = center.stopProgress[id] {
                Divider()
                ModuleStopDetails(center: center, id: id, progress: progress)
            }
            if !status.enabled {
                Button(tr("Enable feature")) { center.setEnabled(id, true) }
                    .buttonStyle(PillButtonStyle(.primary)).disabled(center.changing.contains(id))
                    .accessibilityIdentifier("feature-inspector-enable")
            }
        }
        .padding(Theme.Space.l).frame(maxWidth: .infinity, alignment: .leading).glass()
        .sheet(isPresented: $showRecords) {
            ModuleActivityView(manifest: manifest) { showRecords = false }
        }
    }
}
