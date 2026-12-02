import ModuleKernelCore
import ModuleHost
import ModuleKit
import SwiftUI
import ThermoL10n
import ThermoUI

struct FeatureCenterPage:View {
    @ObservedObject var center:ModuleCenter
    @State private var query = ""

    @State private var showingRuntime = false

    var body: some View {
        let switches = center.switches
        let terms = FeatureCatalogSearch.terms(query)
        let matches = switches.filter { FeatureCatalogSearch.matches($0.manifest, terms: terms, builtin: $0.builtin) }
        WindowPage(title: tr("Feature Center"), subtitle: tr("Choose what runs in Thermo and review its declared access."), trailing: {
            SetupShareControls(center: center)
        }) {
            VStack(alignment: .leading, spacing: Theme.Space.m) {
                SearchField(text: $query, prompt: tr("Search installed features"))
                    .accessibilityIdentifier("module-center-search")
                HStack(spacing: Theme.Space.s) {
                    if terms.isEmpty {
                        Text(tr("%1$@ of %2$@ features are on.", String(switches.filter { $0.enabled }.count), String(switches.count)))
                    } else {
                        Text(tr("Matching features: %@", String(matches.count)))
                    }
                    Button { showingRuntime.toggle() } label: {
                        Image(systemName: "info.circle").frame(width: 22, height: 22)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(tr("Runtime and access records"))
                    .help(tr("Runtime and access records"))
                    .popover(isPresented: $showingRuntime) { runtimeDetails }
                    Spacer()
                    Button(tr("All operation history")) {
                        MainWindow.show(.native(.init(BuiltinModuleManifests.history.id, "home")))
                    }
                    .buttonStyle(.link).font(Theme.secondary)
                }
                .font(Theme.secondary).foregroundStyle(Theme.textSecondary)
                if matches.isEmpty && !terms.isEmpty {
                    InspectorPanel { EmptyState(symbol: "magnifyingglass", title: tr("No matching items")) }
                } else {
                    VStack(spacing: 0) { ModuleSwitches(center: center, switches: matches, terms: terms) }
                        .glass(radius: Theme.radius)
                }
            }
            ModuleMarketSection(model: ModuleMarketModel.shared(center))
        }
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
            if manifest.capabilities.isEmpty {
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
