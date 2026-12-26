import AppKit
import SwiftUI
import CaptureCore
import ThermoL10n
import UniformTypeIdentifiers

struct CaptureSaveSettingsView:View {
    @ObservedObject var model:CaptureSaveModel
    @State private var draft=CaptureSaveSettings()
    @State private var error:String?
    var preview: String { (try? CaptureSaveNaming.relativePath(template:draft.quick.template,width:1920,height:1080,format:draft.quick.format)) ?? tr("Invalid filename template") }
    var body:some View {
        VStack(alignment:.leading,spacing:12) {
            Label(tr("Capture saving and after-actions"), systemImage: "square.and.arrow.down").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if let message=error ?? model.issue { Text(message).foregroundStyle(.red).textSelection(.enabled) }
            ScrollView {
                VStack(alignment:.leading,spacing:14) {
                    GroupBox(tr("Save location")) {
                        VStack(alignment:.leading,spacing:6) {
                            Text(tr("Save in the screenshot toolbar writes here. Without a folder it asks where to save.")).font(.caption).foregroundStyle(.secondary)
                            CaptureDestinationEditor(destination:$draft.quick,available:{model.featureEnabled()})
                        }
                    }
                    if draft.quick.format == .jpeg || draft.automatic.format == .jpeg {
                        HStack { Text(tr("JPEG quality"));Slider(value:$draft.quality,in:0...1);Text("\(Int(draft.quality*100))%").monospacedDigit() }
                    }
                    Text(tr("Supported filename variables: $yyyy$, $MM$, $dd$, $HH$, $mm$, $ss$, $SSS$, $yyyy-MM-dd_HH-mm-ss-SSS$, %width%, %height%, %uuid%, %os%. Use / for subfolders; the selected format sets the extension.")).font(.caption).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(tr("Quick-save filename preview")).font(.caption).foregroundStyle(.secondary)
                        Text(verbatim: preview).font(.system(.body, design: .monospaced))
                            .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                    // 脚本、动作链和自动保存是低频配置，默认收起，基础设置只留保存位置。
                    DisclosureGroup(tr("Advanced")) {
                        VStack(alignment:.leading,spacing:14) {
                            Toggle(tr("Automatically save an extra copy after each successful screenshot"),isOn:$draft.autoSave)
                            GroupBox(tr("Automatic copy")) { CaptureDestinationEditor(destination:$draft.automatic,available:{model.featureEnabled()}) }
                            Toggle(tr("Copy image after a successful manual save"),isOn:$draft.copyAfterManualSave)
                            GroupBox(tr("After-capture chain for scripts")) {
                                VStack(alignment:.leading,spacing:8) {
                                    Text(tr("Runs when a script captures without its own steps, and after the system selector before macOS 14. The screenshot toolbar runs only the button you press.")).font(.caption)
                                    Text(tr("Steps run from top to bottom. An empty chain only keeps the optional automatic copy.")).font(.caption)
                                    ForEach(Array(draft.after.enumerated()),id:\.element) { index,step in
                                        HStack {
                                            Text("\(index+1). "+tr(step.title));Spacer()
                                            Button(tr("Move step up")) { draft.after.swapAt(index,index-1) }.disabled(index == 0)
                                            Button(tr("Move step down")) { draft.after.swapAt(index,index+1) }.disabled(index == draft.after.count-1)
                                            Button(tr("Remove step")) { draft.after.remove(at:index) }
                                        }
                                    }
                                    Menu(tr("Add after-action")) { ForEach(CaptureAfterStep.allCases.filter{!draft.after.contains($0)}) { step in Button(tr(step.title)) { draft.after.append(step) } } }
                                }.padding(6)
                            }
                            Text(tr("Existing files are kept; a number is added on collision. Failed chains stop and open the captured image as a pin. Completed copies and saves are kept.")).font(.caption).foregroundStyle(.secondary)
                        }.padding(.top,8)
                    }
                    if !model.saved.isEmpty { Text(tr("Last saved files")+":\n"+model.saved.map(\.path).joined(separator:"\n")).font(.caption).textSelection(.enabled) }
                }.padding(4)
            }
            Divider()
            HStack {
                Menu {
                    Button { importSettings() } label: { Label(tr("Import capture saving settings…"), systemImage: "square.and.arrow.down") }
                    Button { exportSettings() } label: { Label(tr("Export saved capture saving settings…"), systemImage: "square.and.arrow.up") }
                } label: { Label(tr("More actions"), systemImage: "ellipsis.circle") }.fixedSize()
                Spacer()
                Button(tr("Discard saving changes")) { draft=model.settings;error=nil }
                Button(tr("Apply saving settings")) { if model.apply(draft) {error=nil} }.buttonStyle(.borderedProminent).disabled(model.running)
            }
        }.padding(16).frame(minWidth:760,minHeight:650).onAppear{draft=model.settings}
    }
    private func importSettings() {
        guard model.featureEnabled() else{return}
        let panel=NSOpenPanel();panel.allowedContentTypes=[.json];guard panel.runModal() == .OK,model.featureEnabled(),let url=panel.url else{return}
        do {
            let values=try url.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey]);guard values.isRegularFile == true,values.isSymbolicLink != true,(values.fileSize ?? Int.max)<=65536 else {throw CaptureSaveFailure.invalidSettings}
            var value=try CaptureSaveSettings.decode(Data(contentsOf:url))
            // Folder bookmarks are host-specific. Import paths as drafts and reacquire access when chosen.
            value.quick.bookmark=nil;value.automatic.bookmark=nil;draft=value;error=nil
        } catch {self.error=captureFailureMessage(error)}
    }
    private func exportSettings() {
        guard model.featureEnabled() else{return}
        let panel=NSSavePanel();panel.allowedContentTypes=[.json];panel.nameFieldStringValue="Thermo-capture-saving.json";guard panel.runModal() == .OK,model.featureEnabled(),let url=panel.url else{return}
        do {var value=try model.snapshot();value.quick.bookmark=nil;value.automatic.bookmark=nil;try value.data().write(to:url,options:.atomic)} catch {self.error=captureFailureMessage(error)}
    }
}
private struct CaptureDestinationEditor:View {
    @Binding var destination:CaptureSaveDestination
    var available:()->Bool = {true}
    @State private var error:String?
    var body:some View {
        VStack(alignment:.leading,spacing:8) {
            HStack { Label(destination.directory.isEmpty ? tr("No folder selected") : destination.directory, systemImage: "folder").lineLimit(2).truncationMode(.middle).textSelection(.enabled);Spacer();Button(tr("Choose save folder…")){choose()} }
            HStack { Text(tr("Filename template"));TextField(tr("Filename template"),text:$destination.template) }
            Picker(tr("Image format"),selection:$destination.format) {ForEach(CaptureSaveFormat.allCases,id:\.self){Text($0.rawValue.uppercased()).tag($0)}}.pickerStyle(.segmented)
            if let error {Text(error).foregroundStyle(.red)}
        }.padding(6)
    }
    private func choose() {
        guard available() else{return}
        let panel=NSOpenPanel();panel.canChooseFiles=false;panel.canChooseDirectories=true;panel.canCreateDirectories=true
        guard panel.runModal() == .OK,available(),let url=panel.url else{return}
        do { let bookmark=try url.bookmarkData(options:.withSecurityScope,includingResourceValuesForKeys:nil,relativeTo:nil);destination.directory=url.path;destination.bookmark=bookmark;error=nil }
        catch {self.error=captureFailureMessage(error)}
    }
}
