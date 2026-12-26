import AppKit
import ModuleKit
import SwiftUI
import ThermoL10n
import ThermoUI
import UniformTypeIdentifiers

/// Export and import of which built-in features are on and how they are set up (#50).
struct SetupShareControls:View {
    @ObservedObject var center:ModuleCenter
    @State private var pending:PendingImport?
    @State private var problem:String?
    var body:some View {
        Menu {
            Button { export() } label: { Label(tr("Export setup…"), systemImage: "square.and.arrow.up") }
                .accessibilityIdentifier("module-center-export-setup")
            Button { choose() } label: { Label(tr("Import setup…"), systemImage: "square.and.arrow.down") }
                .accessibilityIdentifier("module-center-import-setup")
        } label: {
            Label(tr("Configuration"), systemImage: "slider.horizontal.3")
                .font(Theme.secondary.weight(.medium))
        }
        .menuStyle(.borderlessButton).fixedSize()
        .help(tr("Import or export feature settings"))
        .sheet(item:$pending){item in SetupImportReview(center:center,review:item.review){pending=nil}}
        .alert(tr("Can't use this file"),isPresented:Binding(get:{problem != nil},set:{if !$0{problem=nil}})){
            Button(tr("OK")){problem=nil}
        } message:{Text(problem ?? "")}
    }
    private func export() {
        let panel=NSSavePanel()
        panel.nameFieldStringValue="Thermo setup.json";panel.allowedContentTypes=[.json]
        panel.message=tr("Contains which features are on and their settings. No personal data, paths or keys.")
        guard panel.runModal() == .OK,let url=panel.url else{return}
        do {try SetupShare.encode(SetupShare.export(NativeModules.all,from:.standard)).write(to:url,options:.atomic)}
        catch {problem=error.localizedDescription}
    }
    private func choose() {
        let panel=NSOpenPanel()
        panel.allowedContentTypes=[.json];panel.allowsMultipleSelection=false
        guard panel.runModal() == .OK,let url=panel.url else{return}
        do {
            let data=try Data(contentsOf:url)
            pending = .init(review:try SetupShare.review(data,manifests:NativeModules.all,current:.standard))
        } catch SetupShare.ReadError.newerVersion {
            problem=tr("This setup was exported by a newer Thermo. Update Thermo first.")
        } catch {
            problem=tr("This is not a Thermo setup file.")
        }
    }
    struct PendingImport:Identifiable {let id=UUID();let review:SetupShare.Review}
}

struct SetupImportReview:View {
    @ObservedObject var center:ModuleCenter
    let review:SetupShare.Review
    let done:()->Void
    @State private var applied=false
    @State private var refused:[String]=[]
    /// Applies the reviewed setup and returns the features that kept their old switch, for example one that is still working.
    @MainActor static func apply(_ review:SetupShare.Review,center:ModuleCenter,defaults:UserDefaults = .standard)->[String] {
        SetupShare.applySettings(review,to:defaults)
        for id in review.switchOff {center.setEnabled(id,false)}
        for id in review.switchOn {center.setEnabled(id,true)}
        return review.switchOff.filter{center.isOn($0)}+review.switchOn.filter{!center.isOn($0)}
    }
    private func name(_ id:String)->String {NativeModules.manifest(id).map{tr($0.name)} ?? id}
    var body:some View {
        VStack(alignment:.leading,spacing:Theme.Space.m){
            Text(tr("Import setup")).font(Theme.heading)
            ScrollView{
                VStack(alignment:.leading,spacing:Theme.Space.m){
                    if review.isEmpty {Text(tr("This setup matches yours. Nothing would change.")).foregroundStyle(Theme.textSecondary)}
                    if !review.switchOn.isEmpty {
                        Text(tr("Features to switch on")).font(Theme.body.weight(.semibold))
                        ForEach(review.switchOn,id:\.self){id in
                            VStack(alignment:.leading,spacing:2){
                                Text(name(id))
                                ForEach(ShellNativeCatalog.catalog.permissionDescriptions(id),id:\.self){Text(tr($0)).font(Theme.secondary).foregroundStyle(Theme.textSecondary)}
                            }
                        }
                    }
                    if !review.switchOff.isEmpty {
                        Text(tr("Features to switch off")).font(Theme.body.weight(.semibold))
                        ForEach(review.switchOff,id:\.self){Text(name($0))}
                    }
                    if !review.settings.isEmpty {
                        Text(tr("%1$@ settings will change.",String(review.settings.count))).foregroundStyle(Theme.textSecondary)
                    }
                    ForEach(refused,id:\.self){id in
                        Text(tr("%1$@ was not switched: %2$@",name(id),center.switchIssues[id] ?? tr("Wait for this feature to finish switching off.")))
                            .foregroundStyle(Theme.caution).fixedSize(horizontal:false,vertical:true)
                    }
                    if applied,!review.settings.isEmpty {
                        Text(tr("Imported. Some settings take effect after Thermo restarts.")).foregroundStyle(Theme.caution)
                    }
                    if !review.ignored.isEmpty {
                        Text(tr("%1$@ entries this version doesn't know are skipped.",String(review.ignored.count))).font(Theme.secondary).foregroundStyle(Theme.textTertiary)
                    }
                }.frame(maxWidth:.infinity,alignment:.leading)
            }.frame(maxHeight:320)
            HStack{
                Spacer()
                if !applied {Button(tr("Cancel"),role:.cancel){done()}.keyboardShortcut(.cancelAction)}
                if applied,review.settings.isEmpty {
                    Button(tr("Close")){done()}.keyboardShortcut(.defaultAction)
                } else if applied {
                    Button(tr("Later")){done()}
                    Button(tr("Restart Thermo")){AppInstallationMonitor.shared.relaunch()}.keyboardShortcut(.defaultAction)
                } else {
                    Button(tr("Import")){
                        refused=Self.apply(review,center:center)
                        if review.settings.isEmpty,refused.isEmpty {done()} else {applied=true}
                    }.keyboardShortcut(.defaultAction).disabled(review.isEmpty)
                }
            }
        }.padding(Theme.Space.l).frame(width:420)
    }
}
