import NativeFeatureAPI
import ThermoUI
import AppKit
import CaptureCore
import CaptureScriptCore
import Carbon
import SwiftUI
import ThermoL10n
import UniformTypeIdentifiers
import ModuleKit
import Translation

func captureFailureMessage(_ error:Error) -> String {
    if case CaptureWordFailure.unsupported(let item)=error { return String(format:tr("Word math export does not support: %@"),item) }
    if case CaptureMathFailure.invalidFormula(let reason)=error { return String(format:tr("Formula could not be rendered: %@"),reason) }
    return tr(error.localizedDescription)
}

@MainActor final class CaptureWorkspace: ObservableObject {
    @Published var issue: String?
    @Published var capturing = false
    @Published var pinCount = 0
    let pinSession:CapturePinSession
    private let screenCaptureAccess:()->Bool
    private let featureEnabled:()->Bool
    private let providedShortcuts:CaptureShortcutModel?
    let captureReads=FeatureTasks()
    let editorWork=FeatureTasks()
    let nativeScriptWork=FeatureTasks()
    var nativeScriptBusy:Bool{nativeScriptWork.hasOperations}
    let nativeScriptAction:((String) async throws->CaptureScriptValue)?
    /// nil uses Thermo's own selector on macOS 14+, and the system `screencapture -i` before that.
    private let makeCaptureProcess:((URL)->Process)?
    static func systemCaptureProcess(_ output:URL) -> Process {
        let task=Process();task.executableURL=URL(fileURLWithPath:"/usr/sbin/screencapture")
        task.arguments=["-i","-x","-t","png",output.path]
        task.standardOutput=FileHandle.nullDevice;task.standardError=FileHandle.nullDevice
        return task
    }
    init(pinSession:CapturePinSession? = nil,
         screenCaptureAccess:@escaping()->Bool={CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess()},
         makeCaptureProcess:((URL)->Process)? = nil,
         featureEnabled:@escaping()->Bool={ true }, shortcuts:CaptureShortcutModel?=nil, nativeScriptAction:((String) async throws->CaptureScriptValue)? = nil) {
        self.nativeScriptAction=nativeScriptAction
        self.screenCaptureAccess=screenCaptureAccess;self.makeCaptureProcess=makeCaptureProcess
        self.featureEnabled=featureEnabled
        nativeScriptWork.enabled=featureEnabled;captureReads.enabled=featureEnabled;editorWork.enabled=featureEnabled
        self.providedShortcuts=shortcuts
        self.pinSession=pinSession ?? CapturePinSession();self.pinSession.enabled=featureEnabled;self.pinSession.onCountChange={ [weak self] in self?.pinCount=$0 }
        self.pinSession.configureEditor={ [weak self] model in
            guard let self else{return}
            model.featureEnabled=self.featureEnabled;model.work=self.editorWork
            model.saveOptions={ [weak self] in try self?.saving.snapshot() ?? CaptureSaveSettings() }
            model.quickSaveImage={ [weak self] document in guard let self else {throw CaptureSaveFailure.invalidSettings};return try self.saving.quickSave(document) }
            model.showSaveSettings={ [weak self] in self?.showSavingSettings() }
        }
    }
    lazy var shortcuts:CaptureShortcutModel = {
        let model=providedShortcuts ?? CaptureShortcutModel(backend:CaptureShortcutModel.backend(),read:{ UserDefaults.standard.data(forKey:CaptureShortcutModel.preferenceKey) },write:{ data in UserDefaults.standard.set(data,forKey:CaptureShortcutModel.preferenceKey) },pinFocused:{ [weak self] in self?.pinSession.focusedEditor() != nil },execute:{ [weak self] action in try self?.perform(action) }).withScriptExecutor(onIssue:{ [weak self] in self?.showActionSettings() }) { [weak self] source in guard let self else {throw CaptureScriptFailure.unavailable};return try await self.executeScript(source) }
        model.featureEnabled=featureEnabled;return model
    }()
    lazy var saving:CaptureSaveModel = {let model=CaptureSaveModel();model.featureEnabled=featureEnabled;return model}()
    private var savingWindow:NSWindowController?
    private var afterTask:Task<Void,Never>?
    private var actionsWindow:NSWindowController?
    private var activated=false
    private var shuttingDown=false
    private var process: Process?
    private var captureDirectory: URL?
    private var captureID:UUID?
    private var screenshotSelector:AnyObject?
    var captureBusy:Bool {capturing || process != nil || screenshotSelector != nil || afterTask != nil || captureReads.count>0 || saving.running}
    private var captureCompletion:((Result<Bool,Error>)->Void)?
    @Published var scriptRunning=false
    var scriptWorker:URL?
    var scriptPasteboard:NSPasteboard?
    private var regionSelector: CaptureRegionSelector?
    private(set) var scrollWindow: NSWindowController?
    private var recordingWindow: CaptureRecordingWindow?
    func activate() {
        guard featureEnabled() else { return }
        guard !activated else { return };activated=true;shuttingDown=false
        pinSession.restoreWindows();shortcuts.activate()
    }
    var enabled:Bool { featureEnabled() }
    func requireEnabled() throws {
        guard featureEnabled() else { throw CaptureScriptFailure.execution(tr("This feature is switched off.")) }
    }
    private func allowUse() -> Bool {
        do { try requireEnabled();return true }
        catch { issue=captureFailureMessage(error);return false }
    }
    func stopFeature() throws {
        guard editorWork.count==0,!editorWork.hasOperations,!nativeScriptBusy,!captureBusy,!scriptRunning,!shortcuts.scriptRunning,!recordingActive,
              !pinSession.batchExport.running,!pinSession.windows.values.contains(where: { $0.model.recognizing }) else {
            throw NativeFeatureBusy(tr("Finish the current capture, recording or export before switching this feature off."))
        }
        if #available(macOS 14, *), let scrolling=scrollWindow as? ScrollCaptureWindow, scrolling.captureRunning {
            throw NativeFeatureBusy(tr("Finish the current capture, recording or export before switching this feature off."))
        }
        do {
            try pinSession.flushForQuit()
            try shortcuts.deactivate()
        } catch {
            throw NativeFeatureBusy(captureFailureMessage(error))
        }
        pinSession.suspendWindows()
        savingWindow?.close();savingWindow=nil;actionsWindow?.close();actionsWindow=nil
        recordingWindow?.close();recordingWindow=nil
        shutdown()
    }
    func shortcutSuffix(for action:CaptureAction) -> String { let value=shortcuts.label(for:action);return value.isEmpty ? "" : "  "+value }
    func showActionSettings(model:CaptureShortcutModel? = nil) {
        guard allowUse() else { return }
        let selectedModel=model ?? shortcuts;selectedModel.activate()
        if actionsWindow == nil {
            let window=NSWindow(contentRect:NSRect(x:0,y:0,width:940,height:620),styleMask:[.titled,.closable,.resizable],backing:.buffered,defer:false)
            window.title=tr("Capture shortcuts and actions");window.isReleasedWhenClosed=false;window.minSize=NSSize(width:780,height:520)
            let content = NSHostingView(rootView: CaptureActionSettingsView(model: selectedModel))
            // The scrollable action list should use the resizable window's height.
            content.sizingOptions = []
            window.contentView = content
            window.center()
            actionsWindow = NSWindowController(window: window)
        }
        actionsWindow?.showWindow(nil);NSApp.activate(ignoringOtherApps:true);actionsWindow?.window?.makeKeyAndOrderFront(nil)
    }
    func showSavingSettings() {
        guard allowUse() else { return }
        if savingWindow == nil {
            let window=NSWindow(contentRect:NSRect(x:0,y:0,width:820,height:760),styleMask:[.titled,.closable,.resizable],backing:.buffered,defer:false)
            window.title=tr("Capture saving and after-actions");window.isReleasedWhenClosed=false
            window.contentView=NSHostingView(rootView:CaptureSaveSettingsView(model:saving));window.center();savingWindow=NSWindowController(window:window)
        }
        savingWindow?.showWindow(nil);NSApp.activate(ignoringOtherApps:true);savingWindow?.window?.makeKeyAndOrderFront(nil)
    }
    func shutdown() {
        captureReads.cancel();editorWork.cancel()
        pinSession.batchExport.cancel()
        shuttingDown=true;if let id=captureID{cancelCapture(id:id)};afterTask?.cancel();afterTask=nil
        if process?.isRunning == true {process?.terminate()}
        cancelScreenshotSelector()
        if let captureDirectory { try? FileManager.default.removeItem(at:captureDirectory) }; captureDirectory = nil
        regionSelector?.cancel(); regionSelector = nil
        scrollWindow?.close()
        shortcuts.shutdown();activated=false
    }
    func capture(after override:[CaptureAfterStep]?=nil,id:UUID=UUID(),completion:((Result<Bool,Error>)->Void)?=nil) {
        do { try requireEnabled() } catch { issue=captureFailureMessage(error);completion?(.failure(error));return }
        guard !captureBusy else {completion?(.failure(CaptureSaveFailure.busy));return}
        var options:CaptureSaveSettings
        do { options=try saving.snapshot();if let override {options.after=override};guard options.valid else {throw CaptureSaveFailure.invalidSettings} }
        catch { if let completion{completion(.failure(error))} else {saving.issue=captureFailureMessage(error);showSavingSettings()};return }
        guard screenCaptureAccess() else {if let completion{completion(.failure(CaptureFailure.captureFailed))} else {report(CaptureFailure.captureFailed)};return}
        issue = nil; capturing = true;captureID=id;captureCompletion=completion
        // Note: 交互截图只跑用户点的输出，不回放默认贴图的动作链 — 见 .agents/notes/implemented/feature/2026-11-10-capture-toolbar.md。
        if makeCaptureProcess == nil, #available(macOS 14, *) {
            selectScreenshot(id:id,options:options,confirm:CaptureSelectionOutput.confirm(override:override,scripted:completion != nil,saved:options.after));return
        }
        // The system selector supports region, Space for window, and Escape to cancel.
        // A unique private directory prevents cancelled captures from reusing old pixels.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("thermo-capture-" + UUID().uuidString, isDirectory: true)
        do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
        catch { failCapture(error);return }
        let output = directory.appendingPathComponent("capture.png")
        captureDirectory = directory
        let task=(makeCaptureProcess ?? Self.systemCaptureProcess)(output)
        let pipelineOptions=options
        task.terminationHandler = { [weak self] task in
            Task { @MainActor in
                defer { try? FileManager.default.removeItem(at: directory) }
                guard let self else{return}
                // Cancellation completes promptly, but the selector still owns its slot until it exits.
                if self.process === task {self.process=nil}
                if self.captureDirectory == directory {self.captureDirectory=nil}
                guard self.captureID == id else {return}
                guard !self.shuttingDown else {self.finishCapture(.failure(CaptureScriptFailure.cancelled));return}
                self.process = nil
                self.captureDirectory = nil
                // Escape produces no file; leave clipboard and existing pins alone.
                guard FileManager.default.fileExists(atPath: output.path) else { self.finishCapture(.success(false));return }
                guard task.terminationStatus == 0 else { self.failCapture(CaptureFailure.captureFailed);return }
                do { self.runCaptured(try CaptureDocument.load(output),scale:CaptureDocument.captureScale(of:output),options:pipelineOptions,id:id) } catch {self.failCapture(error)}
            }
        }
        do { process = task; try task.run() }
        catch {process=nil;captureDirectory=nil;try? FileManager.default.removeItem(at:directory);failCapture(error)}
    }
    @available(macOS 14, *)
    private func selectScreenshot(id:UUID,options:CaptureSaveSettings,confirm:[CaptureAfterStep]?) {
        let selector=CaptureScreenshotSelector(purpose:.screenshot(confirm:confirm),work:captureReads);screenshotSelector=selector
        selector.saveImage={ [weak self] image,scale in self?.saveSelection(image,scale:scale,options:options) ?? .cancelled }
        selector.start { [weak self] result in
            guard let self else{return}
            if self.screenshotSelector === selector {self.screenshotSelector=nil}
            guard self.captureID == id else {return}
            guard !self.shuttingDown else {self.finishCapture(.failure(CaptureScriptFailure.cancelled));return}
            switch result {
            case .failure(let error): self.failCapture(error)
            case .success(.cancelled),.success(.region): self.finishCapture(.success(false))
            case .success(.captured(let image,let scale,let after,let text)):
                var stepOptions=options;stepOptions.after=after
                self.runCaptured(image,scale:scale,options:stepOptions,recognizedText:text,id:id)
            }
        }
    }
    /// The selector's Save: the save location from basic settings when one is set, otherwise a save panel.
    @available(macOS 14, *)
    private func saveSelection(_ image:CGImage,scale:CGFloat,options:CaptureSaveSettings) -> CaptureScreenshotSelector.SaveResult {
        let document=CaptureDocument(image:image,captureScale:scale)
        do {
            if !options.quick.directory.isEmpty {_=try saving.quickSave(document,settings:options);return .saved(copyAfterSave:false)}
            let panel=NSSavePanel(),manual=CaptureManualImageSave()
            manual.configure(panel,name:"Thermo-"+ISO8601DateFormatter().string(from:Date()).replacingOccurrences(of:":",with:"-"))
            guard panel.runModal() == .OK,let url=panel.url else {return .cancelled}
            try manual.save(document,to:url,quality:options.quality)
            return .saved(copyAfterSave:options.copyAfterManualSave)
        } catch {return .failed(error)}
    }
    /// Runs the configured after-capture steps for a freshly selected image.
    private func runCaptured(_ image:CGImage,scale:CGFloat,options:CaptureSaveSettings,recognizedText:String?=nil,id:UUID) {
        afterTask=Task { @MainActor [weak self] in
            guard let self else{return};defer{if self.captureID == nil || self.captureID == id{self.afterTask=nil}}
            let success=await self.processCaptured(image,scale:scale,options:options,recognizedText:recognizedText)
            guard self.captureID == id else{return}
            let scripted=self.captureCompletion != nil
            if Task.isCancelled {self.finishCapture(.failure(CaptureScriptFailure.cancelled))}
            else if success {self.finishCapture(.success(true))}
            else {self.finishCapture(.failure(CaptureScriptFailure.execution(self.saving.issue ?? "Capture failed.")));if !scripted{self.showSavingSettings()}}
        }
    }
    private func cancelScreenshotSelector() {
        if #available(macOS 14, *), let selector=screenshotSelector as? CaptureScreenshotSelector {screenshotSelector=nil;selector.cancel()}
    }
    private func finishCapture(_ result:Result<Bool,Error>) {
        let completion=captureCompletion;captureCompletion=nil;captureID=nil;capturing=false;completion?(result)
    }
    private func failCapture(_ error:Error) {let scripted=captureCompletion != nil;finishCapture(.failure(error));if !scripted{report(error)}}
    func captureAndWait(after steps:[CaptureAfterStep]?=nil) async throws -> Bool {
        let id=UUID();try Task.checkCancellation()
        return try await withTaskCancellationHandler(operation:{
            try await withCheckedThrowingContinuation {continuation in
                if Task.isCancelled{continuation.resume(throwing:CancellationError());return}
                capture(after:steps,id:id,completion:{continuation.resume(with:$0)})
                if Task.isCancelled {cancelCapture(id:id)}
            }
        },onCancel:{Task{@MainActor in self.cancelCapture(id:id)}})
    }
    private func cancelCapture(id:UUID) {
        guard captureID == id else{return}
        if process?.isRunning == true{process?.terminate()}
        afterTask?.cancel()
        finishCapture(.failure(CaptureScriptFailure.cancelled))
        cancelScreenshotSelector()
    }
    /// `recognizedText` is OCR text the user already reviewed in the selector; it is copied as is.
    @discardableResult func processCaptured(_ image:CGImage,scale:CGFloat=1,options:CaptureSaveSettings,recognizedText:String?=nil,pasteboard:NSPasteboard = .general) async -> Bool {
        await saving.run(image,scale:scale,settings:options,pin:{ [weak self] in guard let self else {throw CaptureFailure.captureFailed};try self.pinSession.open($0,scale:scale) },copyImage:{ data in
            pasteboard.clearContents();guard pasteboard.setData(data,forType:.png) else {throw CaptureFailure.exportFailed}
        },copyText:{ text in
            pasteboard.clearContents();guard pasteboard.setString(text,forType:.string) else {throw CaptureFailure.exportFailed}
        },recognize:{ image in if let recognizedText {return recognizedText};return try await CaptureSaveModel.recognizeText(image) })
    }
    func importImage() {
        guard allowUse() else { return }
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.image]; panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            do { open(try CaptureDocument.load(url)) } catch { report(error) }
        }
    }
    func captureScrolling() {
        guard allowUse() else { return }
        if #available(macOS 14, *) {
            if let scrolling=scrollWindow as? ScrollCaptureWindow,scrolling.captureRunning || scrolling.window?.isVisible == true {scrolling.showWindow(nil);return}
            if let scrollWindow, scrollWindow.window?.isVisible == true { scrollWindow.showWindow(nil); return }
            selectRegion(confirmTitle: tr("Start scrolling capture")) { [weak self] region in
                guard let self,self.enabled,let region else{return}
                if let scrolling=self.scrollWindow as? ScrollCaptureWindow,scrolling.captureRunning || scrolling.window?.isVisible == true{scrolling.showWindow(nil);return}
                self.showScrollCapture(ScrollCaptureWindow(region:region,open:{[weak self] in self?.open($0,scale:region.scale)}))
            }
        } else { issue = tr("Scrolling capture requires macOS 14 or later."); showIssue() }
    }
    /// The window holds the stitched image; let go of it once it is closed and its last frame is done.
    @available(macOS 14, *)
    func showScrollCapture(_ window:ScrollCaptureWindow) {
        scrollWindow=window
        window.onRetired={ [weak self,weak window] in
            // Reopened while the last frame was finishing: closing it again releases it.
            guard let self,let window,self.scrollWindow === window,window.window?.isVisible != true,!window.captureRunning else{return}
            self.scrollWindow=nil
        }
        window.showWindow(nil)
    }
    func recordScreen(draftsOnly: Bool = false) {
        guard allowUse() else { return }
        if let recordingWindow, recordingWindow.model.active || recordingWindow.model.exporting {
            recordingWindow.showWindow(nil); return
        }
        recordingWindow?.close()
        if draftsOnly {
            let window = CaptureRecordingWindow(region:nil,available:featureEnabled); recordingWindow = window; window.showWindow(nil); return
        }
        selectRegion(confirmTitle: tr("Start recording")) { [weak self] region in
            guard let self,self.enabled,let region else{return}
            if let recording=self.recordingWindow,recording.model.active || recording.model.exporting{recording.showWindow(nil);return}
            let window = CaptureRecordingWindow(region:region,available:self.featureEnabled); self.recordingWindow = window; window.showWindow(nil)
        }
    }
    /// Region picking for long screenshots and recording: the screenshot selector on macOS 14+,
    /// the older live overlay before that.
    private func selectRegion(confirmTitle:String,completion:@escaping(CaptureRegionSelector.Region?)->Void) {
        guard regionSelector == nil, screenshotSelector == nil else { return }
        if #available(macOS 14, *) {
            guard screenCaptureAccess() else {report(CaptureFailure.captureFailed);completion(nil);return}
            let selector=CaptureScreenshotSelector(purpose:.region(confirmTitle:confirmTitle),work:captureReads);screenshotSelector=selector
            selector.start { [weak self] result in
                guard let self else{return}
                if self.screenshotSelector === selector {self.screenshotSelector=nil}
                switch result {
                case .success(.region(let region)): completion(region)
                case .failure(let error): self.report(error);completion(nil)
                default: completion(nil)
                }
            }
            return
        }
        let selector = CaptureRegionSelector(); regionSelector = selector
        selector.select { [weak self] region in self?.regionSelector = nil;completion(region) }
    }
    var recordingActive: Bool { recordingWindow?.model.active == true || recordingWindow?.model.exporting == true }
    func prepareTermination()->NativeTerminationDecision {
        if pinSession.batchExport.running {
            pinSession.batchExport.noteQuitBlocked();pinSession.showLibrary();return .cancel
        }
        if afterTask != nil || saving.running {
            saving.issue=tr("Wait for the capture action chain to finish before quitting.");showSavingSettings();return .cancel
        }
        do{try pinSession.flushForQuit()}catch{report(error);return .cancel}
        guard recordingActive else{return .allow}
        return .deferred(NativeTerminationTicket{await self.finishRecordingForQuit()})
    }
    func finishFeatureStop() async {
        await afterTask?.value
        await nativeScriptWork.finish();await captureReads.finish();await editorWork.finish()
        if #available(macOS 14,*),let scrolling=scrollWindow as? ScrollCaptureWindow{await scrolling.finishStopping()}
    }
    func finishRecordingForQuit() async -> Bool {
        guard let model = recordingWindow?.model else { return true }
        if model.exporting { recordingWindow?.showWindow(nil); return false }
        await model.stop()
        if model.phase == .failed { recordingWindow?.showWindow(nil); return false }
        return !model.active
    }
    func pinClipboard(asText:Bool=false,asLaTeX:Bool=false) {
        guard allowUse() else { return }
        do { switch try CapturePinClipboard.read(.general,asText:asText,asLaTeX:asLaTeX) {
            case .image(let image):try pinSession.open(image)
            case .content(let content):try pinSession.open(content)
        } } catch { report(error) }
    }
    func open(_ image: CGImage,scale:CGFloat=1) {
        guard allowUse() else { return }
        do { try pinSession.open(image,scale:scale) } catch { report(error) }
    }
    func showPinLibrary() { guard allowUse() else { return };pinSession.showLibrary() }
    func restoreLastPin() { guard allowUse() else { return };do { try pinSession.restore() } catch { report(error) } }
    func showAll() { guard allowUse() else { return };do { try pinSession.setAllHidden(false) } catch { report(error) } }
    func hideAll() { guard allowUse() else { return };do { try pinSession.setAllHidden(true) } catch { report(error) } }
    func closeAll() { guard allowUse() else { return };pinSession.closeAll() }
    func perform(_ action:CaptureAction) throws {
        try requireEnabled()
        switch action {
        case .script:throw CaptureScriptFailure.execution("Run a configured script entry with its source.")
        case .restoreMouseInteraction:pinSession.restoreMouseInteraction()
        case .togglePassthrough:
            guard let editor=pinSession.editorUnderMouse() ?? pinSession.activeEditor() else {throw CaptureActionFailure.noPin}
            editor.model.mousePassthrough.toggle()
        case .screenshot:capture()
        case .screenshotCopy:capture(after:[.copyImage])
        case .screenshotOCR:capture(after:[.copyText])
        case .screenshotQuickSave:capture(after:[.quickSave])
        case .saveSettings:showSavingSettings()
        case .pinClipboard:pinClipboard()
        case .pinText:pinClipboard(asText:true)
        case .pinLaTeX:pinClipboard(asLaTeX:true)
        case .openImage:importImage()
        case .scrolling:captureScrolling()
        case .recording:recordScreen()
        case .recordingDrafts:recordScreen(draftsOnly:true)
        case .pinGroups:showPinLibrary()
        case .shortcutSettings:showActionSettings()
        case .nextGroup,.previousGroup:
            guard let index=pinSession.library.groups.firstIndex(where:{ $0.id == pinSession.library.currentGroupID }) else { throw CapturePinFailure.invalidLibrary }
            let groups=pinSession.library.groups,next=(index+(action == .nextGroup ? 1 : groups.count-1))%groups.count
            try pinSession.switchGroup(groups[next].id)
        case .restorePin:try pinSession.restore()
        case .showPins:try pinSession.setAllHidden(false)
        case .hidePins:try pinSession.setAllHidden(true)
        case .togglePins:
            let visible=pinSession.library.pins.contains { $0.groupID == pinSession.library.currentGroupID && $0.closedAt == nil && !$0.hidden }
            try pinSession.setAllHidden(visible)
        case .closePins:pinSession.closeAll()
        default:
            guard let editor=pinSession.activeEditor(includeHidden:action == .showPin) else { throw CaptureActionFailure.noPin }
            let model=editor.model
            guard !action.imageOnly || model.pinContent == nil else { throw CaptureActionFailure.imageRequired }
            if action.requiresUnlockedPin {try model.requireEditable()}
            switch action {
            case .showPin:if let id=pinSession.windows.first(where:{ $0.value === editor })?.key { try pinSession.showPin(id) }
            case .closePin:editor.window?.performClose(nil)
            case .copyImage:model.copy()
            case .copyContent:if let content=model.pinContent { try CapturePinClipboard.copy(content,to:.general) } else { model.copy() }
            case .saveImage:model.save()
            case .quickSaveImage:try model.quickSave()
            case .recognize:model.recognize();editor.showWindow(nil)
            case .toggleTop:model.pinned.toggle();model.changeWindow?()
            case .toggleLock:model.locked.toggle();model.changeWindow?()
            case .resetZoom:model.zoom=1;model.pan = .zero
            case .grayscale,.invert,.brightnessUp,.brightnessDown,.resetImageAdjustments:try model.applyColorAction(action)
            case .rotateLeft:try model.transformImage(.rotateCounterclockwise)
            case .flipVertical:try model.transformImage(.flipVertical)
            case .rotate:try model.transformImage(rotateClockwise:true)
            case .flip:try model.transformImage(flipHorizontal:true)
            case .undo:model.undoAnnotation()
            case .redo:model.redoAnnotation()
            default:break
            }
        }
    }
    func report(_ error: Error) { issue = captureFailureMessage(error); showIssue() }
    var presentIssue:(String)->Void={ text in
        let alert = NSAlert(); alert.messageText = tr("Screenshots and pins"); alert.informativeText = text; alert.runModal()
    }
    private func showIssue() { presentIssue(issue ?? "") }
}

@MainActor final class CaptureEditorModel: ObservableObject {
    @Published var document: CaptureDocument { didSet {
        revision += 1; pickedImagePixel=nil;cropSelection=nil; recognition = "";onMutation?(true)
        selectedAnnotations=selectedAnnotations.filter {document.annotations.indices.contains($0)}
    } }
    private(set) var revision = 0
    @Published var tool: CaptureTool = .move {didSet {if tool != .crop {cropSelection=nil}}}
    @Published var cropSelection:CGRect?
    @Published private(set) var selectedAnnotations:Set<Int> = []
    var selectedAnnotation:Int? {
        get {selectedAnnotations.count == 1 ? selectedAnnotations.first : nil}
        set {selectAnnotations(newValue.map{[$0]} ?? [])}
    }
    func selectAnnotations(_ indices:Set<Int>) {
        lastStyleEdit=nil
        selectedAnnotations=indices.filter{document.annotations.indices.contains($0)}
        if let index=selectedAnnotation {
            let item=document.annotations[index];color=Color(nsColor:item.color);lineWidth=item.width;text=item.text;annotationOptions=item.options
        }
    }
    func selectAllAnnotations() {guard !locked else{return};selectingOCRText=false;tool = .select;selectAnnotations(Set(document.annotations.indices))}
    @Published var pickingImageColor=false {didSet {if pickingImageColor {selectingOCRText=false;cropSelection=nil;selectAnnotations([])}}}
    @Published var pickedImagePixel:CaptureImagePixel?
    @Published var pixelColorFormat:CapturePinColor.Format = .rgb
    @Published var connectedLine=false
    @Published var nextSequenceNumber=1
    func chooseTool(_ tool:CaptureTool) {
        pickingImageColor=false;pickedImagePixel=nil;selectingOCRText=false;selectAnnotations([])
        if tool == .number,self.tool != .number {
            annotationOptions.numberLeader=true
            nextSequenceNumber=max(nextSequenceNumber,(document.annotations.filter{$0.tool == .number}.compactMap{$0.options.numberValue ?? Int($0.text)}.filter{(1...3999).contains($0)}.max() ?? 0)+1)
        }
        self.tool=tool
    }
    @Published var arrowCommentEditingID=UUID()
    @Published var annotationOptions=CaptureAnnotationOptions()
    @Published var color = Color.red
    @Published var lineWidth: Double = 4
    @Published var text = ""
    @Published var recognition = "" {didSet {if oldValue != recognition {ocrSegments=[];selectedOCRSegments=[];selectingOCRText=false}}}
    @Published var ocrSegments:[CaptureTextSegment]=[]
    var copyPasteboard:NSPasteboard?
    @Published var selectedOCRSegments:Set<Int>=[]
    @Published var selectingOCRText=false {didSet {selectedOCRSegments=[];if selectingOCRText {pickingImageColor=false;pickedImagePixel=nil;cropSelection=nil;selectAnnotations([])}}}
    @Published var recognizing = false
    @Published var pinContent:CapturePinContent?
    var makeImageCopy:((CGImage)->Void)?
    var snapshotPinContent:(() async throws -> CGImage)?
    @Published var pinContentSaveError:String?
    @Published var pinTextReloadID=UUID()
    func revertUnsavedPinText() { pinContentSaveError=nil;error=nil;pinTextReloadID=UUID() }
    func updatePinContent(_ content:CapturePinContent,derivedHTMLText:Bool=false) throws {
        guard featureEnabled() else{throw CaptureScriptFailure.execution(tr("This feature is switched off."))}
        if locked {
            // Loading an unchanged HTML pin may fill its initially empty, derived plain text.
            // No source, formatting or other content change is allowed through this path.
            guard derivedHTMLText,case .text(let previous)=pinContent,case .text(let next)=content,
                  previous.usesHTML,previous.plain.isEmpty,!next.plain.isEmpty,next.plain.utf8.count<=1024*1024 else {throw CaptureActionFailure.pinLocked}
            var expected=previous;expected.plain=next.plain
            guard expected == next else {throw CaptureActionFailure.pinLocked}
        }
        do {
            let image=try content.previewImage()
            pinContentSaveError=nil;pinContent=content;document=CaptureDocument(image:image)
        } catch { pinContentSaveError=captureFailureMessage(error);throw error }
    }
    var onMutation:((Bool)->Void)?
    var showPinLibrary:(() -> Void)?
    @Published var pinTitle="" { didSet { changeWindow?();onMutation?(false) } }
    @Published var locked=false { didSet { if locked {cropSelection=nil};changeWindow?();onMutation?(false) } }
    /// Interaction is temporary, never stored in a pin snapshot or restored after reopening.
    @Published var mousePassthrough=false {didSet {interactionWindow?();onInteractionChange?()}}
    var interactionWindow:(()->Void)?
    var onInteractionChange:(()->Void)?
    @Published var shadow=true { didSet { changeWindow?();onMutation?(false) } }
    @Published var pan=CGPoint.zero { didSet { onMutation?(false) } }
    @Published var opacity: Double = 1 { didSet { onMutation?(false) } }
    @Published var pinned = true { didSet { onMutation?(false) } }
    @Published var error: String?
    @Published var zoom: Double = 1 { didSet { onMutation?(false) } }
    var changeWindow: (() -> Void)?
    init(image: CGImage) { document = CaptureDocument(image: image) }
    func selectAnnotation(_ index:Int?) {
        if index != nil {selectingOCRText=false}
        selectedAnnotation=index
    }
    /// Sliders, the colour panel and typing report every tick. Ticks of one control on one annotation
    /// that follow closely, with no other edit between them, share one undo step.
    private enum StyleField {case color,width,text,strength,zoom,opacity,angle,arrowComment}
    private var lastStyleEdit:(index:Int,field:StyleField,revision:Int,time:TimeInterval)?
    var styleClock:()->TimeInterval={ProcessInfo.processInfo.systemUptime}
    static let styleGesturePause:TimeInterval=0.75
    /// The one continuous control that differs; nil for menus, toggles and several changes at once.
    private static func continuousField(_ old:CaptureAnnotation,_ new:CaptureAnnotation) -> StyleField? {
        var fields:[StyleField]=[]
        // The first tick also turns a system colour into its RGB equivalent; that is not a colour edit.
        if old.color.usingColorSpace(.deviceRGB) != new.color.usingColorSpace(.deviceRGB) {fields.append(.color)}
        if old.width != new.width {fields.append(.width)}
        if old.text != new.text {fields.append(.text)}
        var options=old.options
        if options.strength != new.options.strength {options.strength=new.options.strength;fields.append(.strength)}
        if options.zoom != new.options.zoom {options.zoom=new.options.zoom;fields.append(.zoom)}
        if options.opacity != new.options.opacity {options.opacity=new.options.opacity;fields.append(.opacity)}
        if options.angle != new.options.angle {options.angle=new.options.angle;fields.append(.angle)}
        if options.arrowComment != new.options.arrowComment {options.arrowComment=new.options.arrowComment;fields.append(.arrowComment)}
        return fields.count == 1 && options == new.options ? fields[0] : nil
    }
    func applySelectedStyle() {
        guard !locked,let index=selectedAnnotation,document.annotations.indices.contains(index) else { return }
        var item=document.annotations[index]
        let nextColor=NSColor(color)
        guard item.color != nextColor || item.width != lineWidth || item.text != text || item.options != annotationOptions else { return }
        item.color=nextColor;item.width=lineWidth;item.text=text;item.options=annotationOptions
        let field=Self.continuousField(document.annotations[index],item),now=styleClock()
        let continuing=lastStyleEdit.map{$0.index == index && $0.field == field && $0.revision == revision && now-$0.time < Self.styleGesturePause} ?? false
        document.replaceAnnotation(at:index,with:item,continuing:continuing)
        lastStyleEdit=field.map{(index,$0,revision,now)}
    }
    var featureEnabled:()->Bool = {true}
    var work=FeatureTasks()
    var recognizeImage:@Sendable (CGImage,Bool)throws->CaptureRecognition = {try CaptureRecognition.recognize($0,includeGeometry:$1)}
    func performUserAction(_ action:()throws->Void){
        guard featureEnabled(),let ticket=work.beginOperation() else{return}
        defer{work.endOperation(ticket)}
        do{try action();error=nil}catch{if featureEnabled(){self.error=captureFailureMessage(error)}}
    }
    func requireEditable() throws {guard featureEnabled() else{throw CaptureScriptFailure.execution(tr("This feature is switched off."))};guard !locked else {throw CaptureActionFailure.pinLocked}}
    func transformImage(_ operation:CaptureImageTransform) throws {
        try requireEditable();guard pinContent==nil else {throw CaptureActionFailure.imageRequired}
        try document.transform(operation)
    }
    func transformImage(rotateClockwise:Bool=false,flipHorizontal:Bool=false) throws {
        try requireEditable();guard pinContent==nil else {throw CaptureActionFailure.imageRequired};try document.transform(rotateClockwise:rotateClockwise,flipHorizontal:flipHorizontal)
    }
    func undoAnnotation() { guard !locked else{return};document.undo();if let selectedAnnotation {selectAnnotation(selectedAnnotation)} }
    func redoAnnotation() { guard !locked else{return};document.redo();if let selectedAnnotation {selectAnnotation(selectedAnnotation)} }
    func deleteSelected() {
        guard !locked else{return}
        document.removeAnnotations(at:selectedAnnotations);selectedAnnotations=[]
    }
    /// Only the canvas knows its current fit, pan and viewport.
    var revealAnnotation: ((CGRect) -> Void)?
    var imageDisplayScale:(()->CGFloat?)?
    func displayedDocument() throws -> CaptureDocument {
        guard let scale=imageDisplayScale?() else {throw CaptureImageExportFailure.viewUnavailable}
        return try CaptureImageExport.displayed(document,scale:scale,opacity:opacity)
    }
    func copyDisplayedImage() {
        do {copyDocument(try displayedDocument())} catch {self.error=tr(error.localizedDescription)}
    }
    func copy() {copyDocument(document)}
    func copyDocument(_ output:CaptureDocument) {
        guard featureEnabled() else{return}
        do {
            let data = try output.data()
            let board=copyPasteboard ?? .general
            board.clearContents();board.setData(data,forType:.png)
        } catch { self.error = tr(error.localizedDescription) }
    }
    var saveOptions:(()throws->CaptureSaveSettings)?
    var quickSaveImage:((CaptureDocument)throws->URL)?
    var showSaveSettings:(()->Void)?
    @Published var savedImagePath:String?
    func quickSave() throws {
        guard featureEnabled() else{throw CaptureScriptFailure.execution(tr("This feature is switched off."))}
        guard let quickSaveImage else {throw CaptureSaveFailure.missingDirectory}
        savedImagePath=try quickSaveImage(document).path;error=nil
    }
    func save(displayed:Bool=false) {
        guard featureEnabled(),let ticket=work.beginOperation() else{return}
        defer{work.endOperation(ticket)}
        let options:CaptureSaveSettings,output:CaptureDocument
        do {
            options=try saveOptions?() ?? CaptureSaveSettings()
            output=displayed ? try displayedDocument() : document
        } catch {self.error=captureFailureMessage(error);return}
        let panel = NSSavePanel(),manual=CaptureManualImageSave()
        manual.configure(panel,name:(displayed ? "Thermo-display-" : "Thermo-") + ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-"))
        guard panel.runModal() == .OK,featureEnabled(),let url=panel.url else{return}
        do {
            try manual.save(output,to:url,quality:options.quality)
            savedImagePath=url.path;error=nil
            if options.copyAfterManualSave {copyDocument(output)}
        } catch { self.error = tr(error.localizedDescription) }
    }
    func recognizeForScript() async throws -> String {
        guard featureEnabled(),!recognizing else{throw CaptureSaveFailure.busy}
        let image=try document.rendered(),initial=revision;recognizing=true;defer{recognizing=false}
        let execute=recognizeImage
        let result=try await Task.detached(priority:.userInitiated){try execute(image,false)}.value
        try Task.checkCancellation();guard featureEnabled() else{throw CaptureScriptFailure.unavailable};guard initial == revision else {throw CaptureScriptFailure.execution("The image changed. Run recognition again.")}
        let value=([result.text]+result.codes).filter{!$0.isEmpty}.joined(separator:"\n");guard !value.isEmpty else {throw CaptureSaveFailure.noText};recognition=value;error=nil;return value
    }
    /// Covers e-mail addresses, numbers and keys with opaque boxes, left selected so each can be checked or deleted.
    func redactSensitiveText() {
        guard featureEnabled(),work.acceptsWork,!recognizing,!locked else{return}
        do {
            let image=try document.rendered(),revision=self.revision,execute=recognizeImage,size=document.size
            recognizing=true;error=nil
            work.runOnMain {
                defer{self.recognizing=false}
                do {
                    let found=try await Task.detached(priority:.userInitiated){CaptureSensitiveText.areas(in:try execute(image,true),size:size)}.value
                    guard self.featureEnabled(),!Task.isCancelled else{return}
                    guard self.revision == revision,!self.locked else{self.error=tr("The image changed. Run recognition again.");return}
                    guard !found.rects.isEmpty else {
                        self.error=found.unplaced > 0 ? tr("Some sensitive text could not be located. Cover it by hand.") : tr("No sensitive text recognized. Check the picture yourself before sharing.")
                        return
                    }
                    let first=self.document.annotations.count
                    self.document.append(contentsOf:found.rects.map{CaptureAnnotation(tool:.redact,points:[CGPoint(x:$0.minX,y:$0.minY),CGPoint(x:$0.maxX,y:$0.maxY)])})
                    self.chooseTool(.select);self.selectAnnotations(Set(first..<self.document.annotations.count))
                    if found.unplaced > 0 {self.error=tr("Some sensitive text could not be located. Cover it by hand.")}
                } catch {if self.featureEnabled(),!Task.isCancelled{self.error=tr(error.localizedDescription)}}
            }
        } catch {self.error=tr(error.localizedDescription)}
    }
    func recognize() {
        guard featureEnabled(),work.acceptsWork,!recognizing else{return}
        do {
            let image = try document.rendered()
            let revision=self.revision,execute=recognizeImage
            recognizing = true; error = nil
            work.runOnMain {
                defer{self.recognizing=false}
                do {
                    let result = try await Task.detached(priority: .userInitiated) { try execute(image,true) }.value
                    guard self.featureEnabled(),!Task.isCancelled else{return}
                    if self.revision == revision {
                        self.recognition = ([result.text] + result.codes).filter { !$0.isEmpty }.joined(separator: "\n")
                        self.ocrSegments=result.segments;self.selectedOCRSegments=[];self.selectingOCRText=false
                        if self.recognition.isEmpty { self.error = tr("No text or barcode found.") }
                    } else { self.error = tr("The image changed. Run recognition again.") }
                } catch {if self.featureEnabled(),!Task.isCancelled{self.error=tr(error.localizedDescription)}}
            }
        } catch { self.error = tr(error.localizedDescription) }
    }
}

@MainActor final class CaptureEditor: NSWindowController, NSWindowDelegate {
    let model: CaptureEditorModel
    private let onClose: () -> Void
    private let shouldClose:(() -> Bool)?
    var onWindowChange:(() -> Void)?
    var onActivate:(() -> Void)?
    init(image: CGImage, onClose: @escaping () -> Void,shouldClose:(() -> Bool)? = nil) {
        model = CaptureEditorModel(image: image); self.onClose = onClose;self.shouldClose=shouldClose
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 880, height: 650), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = tr("Screenshots and pins"); window.isReleasedWhenClosed = false
        window.level = .floating; window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.minSize = NSSize(width: 600, height: 360); window.center()
        super.init(window: window); window.delegate = self
        model.changeWindow = { [weak self] in
            guard let self, let window = self.window else { return }
            window.alphaValue = self.model.opacity; window.level = self.model.pinned ? .floating : .normal
            self.applyMouseInteraction()
            window.hasShadow=self.model.shadow;window.isMovable = !self.model.locked
            window.styleMask=self.model.locked ? [.titled,.closable,.miniaturizable] : [.titled,.closable,.miniaturizable,.resizable]
        }
        model.interactionWindow={ [weak self] in self?.applyMouseInteraction() }
        window.contentView = NSHostingView(rootView: CaptureEditorRoot(model:model))
    }
    private func applyMouseInteraction() {
        guard let window else {return}
        window.ignoresMouseEvents=model.mousePassthrough
        if model.mousePassthrough {window.makeFirstResponder(nil)}
        let title=model.pinTitle.isEmpty ? tr("Screenshots and pins") : model.pinTitle
        window.title=title+(model.mousePassthrough ? " · "+tr("Mouse passthrough") : "")
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    func windowShouldClose(_ sender:NSWindow) -> Bool { shouldClose?() ?? true }
    func windowWillClose(_ notification: Notification) { onClose() }
    func windowDidBecomeKey(_ notification:Notification) { onActivate?() }
    func windowDidMove(_ notification:Notification) { onWindowChange?() }
    func windowDidResize(_ notification:Notification) { onWindowChange?() }
}

private struct CaptureEditorRoot:View {
    @ObservedObject var model:CaptureEditorModel
    var body:some View { Group { if model.pinContent != nil { CaptureTypedPinView(model:model) } else { CaptureEditorView(model:model) } } }
}

private struct CaptureEditorView: View {
    @ObservedObject var model: CaptureEditorModel
    var body: some View {
        VStack(spacing: 0) {
            CaptureEditorToolbar(model: model)
            Divider()
            // Holding Option only samples while it is down: a row coming and going would move the picture under the pointer.
            if model.pickingImageColor { CaptureImageColorProbeControls(model:model) }
            CaptureAnnotationControls(model:model).disabled(model.locked)
            if model.tool == .crop {CaptureCropControls(model:model).disabled(model.locked)}
            if model.tool == .text || model.tool == .watermark {
                TextField(tr("Annotation text"), text: $model.text).textFieldStyle(.roundedBorder).padding(8).disabled(model.locked)
            }
            CaptureCanvas(model: model).frame(maxWidth: .infinity, maxHeight: .infinity)
            if !model.recognition.isEmpty {
                TextEditor(text: $model.recognition).font(.system(.body, design: .monospaced)).frame(height: 120).disabled(model.recognizing)
                HStack {
                    if !model.ocrSegments.isEmpty {Toggle(tr("Select text in image"),isOn:$model.selectingOCRText)}
                    Button(tr(model.selectedOCRSegments.isEmpty ? "Copy recognized text" : "Copy selected text")) {model.copyOCRText()}
                        .keyboardShortcut(model.selectingOCRText ? KeyboardShortcut("c",modifiers:.command) : nil)
                    if #available(macOS 14.4, *) {
                        CaptureTranslateButton(text:model.selectedOCRSegments.isEmpty ? model.recognition : model.selectedOCRText)
                    }
                }.padding(4)
            }
            if let path=model.savedImagePath { Text(String(format:tr("Saved to %@"),path)).font(.caption).textSelection(.enabled) }
            if let error = model.error { Text(error).foregroundStyle(.red).textSelection(.enabled).padding(6) }
            if model.recognizing { HStack { ProgressView().controlSize(.small); Text(tr("Recognizing text and barcodes…")) }.padding(6) }
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { displayControls; Spacer(minLength: 12); exportControls }
                VStack(spacing: 6) {
                    HStack { displayControls; Spacer() }
                    HStack { Spacer(); exportControls }
                }
            }
            .controlSize(.small).padding(.horizontal, 10).padding(.vertical, 6)
        }
    }
    @ViewBuilder private var displayControls: some View {
        Toggle(tr("Keep on top"), isOn: $model.pinned).onChange(of: model.pinned) { _ in model.changeWindow?() }
        Image(systemName: "circle.lefthalf.filled").foregroundStyle(.secondary).help(tr("Pin opacity")).accessibilityHidden(true)
        Slider(value: $model.opacity, in: 0.2...1).disabled(model.locked).frame(width: 80).help(tr("Pin opacity")).accessibilityLabel(tr("Pin opacity")).onChange(of: model.opacity) { _ in model.changeWindow?() }
        Image(systemName: "magnifyingglass").foregroundStyle(.secondary).help(tr("Zoom")).accessibilityHidden(true)
        Slider(value: $model.zoom, in: 0.25...4).disabled(model.locked).frame(width: 70).help(tr("Zoom")).accessibilityLabel(tr("Zoom"))
        Text("\(model.document.image.width) × \(model.document.image.height)").font(.caption).foregroundStyle(.secondary)
    }
    @ViewBuilder private var exportControls: some View {
        Button { model.recognize() } label: {
            Label(tr("Text / QR"), systemImage: "text.viewfinder").padding(.horizontal, 4).frame(height: 24)
        }
        .buttonStyle(CaptureToolbarButtonStyle()).disabled(model.recognizing)
        Button { model.redactSensitiveText() } label: {
            Label(tr("Hide sensitive text"), systemImage: "eye.slash").padding(.horizontal, 4).frame(height: 24)
        }
        .buttonStyle(CaptureToolbarButtonStyle()).disabled(model.recognizing || model.locked)
        .help(tr("Covers e-mail addresses, phone, ID and card numbers, IP addresses, keys and passwords. Recognized on this Mac; check the result before sharing."))
        Divider().frame(height: 14)
        Button { model.copy() } label: {
            Label(tr("Copy image"), systemImage: "doc.on.doc").padding(.horizontal, 4).frame(height: 24)
        }
        .buttonStyle(CaptureToolbarButtonStyle()).keyboardShortcut(model.selectingOCRText ? nil : KeyboardShortcut("c",modifiers:.command))
        Menu {
            Button(tr("Copy full-resolution image")){model.copy()}
            Button(tr("Copy displayed-size image")){model.copyDisplayedImage()}
            Button(tr("Save full-resolution image…")){model.save()}
            Button(tr("Save displayed-size image…")){model.save(displayed:true)}
            Divider()
            Button(tr("Quick save")) {do {try model.quickSave()} catch {model.error=captureFailureMessage(error)}}.keyboardShortcut("s",modifiers:[.command,.shift])
            Button(tr("Capture saving and after-actions")){model.showSaveSettings?()}
        } label: { Image(systemName: "ellipsis.circle").frame(width: 24, height: 24) }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help(tr("Saving options")).accessibilityLabel(tr("Saving options"))
        Button { model.save() } label: { Label(tr("Save image…"), systemImage: "square.and.arrow.down") }
            .buttonStyle(PillButtonStyle(prominent: true, color: .accentColor))
            .keyboardShortcut("s", modifiers: .command)
    }
}

private struct CaptureEditorToolbar: View {
    @ObservedObject var model: CaptureEditorModel
    private let frequent: [CaptureTool] = [.move, .select, .rectangle, .arrow, .pencil, .text, .crop]
    @State private var adjusting = false
    @State private var framing = false
    @State private var showingPin = false

    var body: some View {
        HStack(spacing: 8) {
            tools.disabled(model.locked)
            // These two stay usable on a locked pin: sampling changes nothing, and this is where it is unlocked.
            Button { model.togglePickingImageColor() } label: { Image(systemName: "eyedropper").frame(width: 24, height: 24) }
                .buttonStyle(CaptureToolbarButtonStyle(selected: model.pickingImageColor))
                .help(tr("Pick image color")).accessibilityLabel(tr("Pick image color"))
                .accessibilityAddTraits(model.pickingImageColor ? .isSelected : [])
            Button { showingPin.toggle() } label: {
                Image(systemName: model.locked ? "lock.fill" : "pin").frame(width: 24, height: 24)
            }
            .buttonStyle(CaptureToolbarButtonStyle(selected: model.locked))
            .help(tr("Pin options")).accessibilityLabel(tr("Pin options")).accessibilityValue(model.locked ? tr("Lock pin") : "")
            .popover(isPresented: $showingPin, arrowEdge: .bottom) { CapturePinOptions(model: model) }
        }
        .buttonStyle(.borderless).controlSize(.small)
        .padding(.horizontal, 10).padding(.vertical, 4)
    }

    private var tools: some View {
        HStack(spacing: 8) {
            HStack(spacing: 1) {
                ForEach(frequent) { tool in
                    if tool == .rectangle || tool == .crop {
                        Divider().frame(height: 15).padding(.horizontal, 4)
                    }
                    Button { model.chooseTool(tool) } label: {
                        Image(systemName: tool.symbol).font(.system(size: 14, weight: .medium))
                            .frame(width: 26, height: 26)
                    }
                    .buttonStyle(CaptureToolbarButtonStyle(selected: model.tool == tool))
                    .help(tr(tool.label)).accessibilityLabel(tr(tool.label))
                    .accessibilityAddTraits(model.tool == tool ? .isSelected : [])
                }
                Menu {
                    ForEach(CaptureTool.allCases.filter { !frequent.contains($0) }) { tool in
                        Button { model.chooseTool(tool) } label: {
                            Label(tr(tool.label), systemImage: model.tool == tool ? "checkmark" : tool.symbol)
                        }
                    }
                } label: {
                    Image(systemName: frequent.contains(model.tool) ? "ellipsis" : model.tool.symbol)
                        .foregroundStyle(frequent.contains(model.tool) ? Color.primary : Color.accentColor)
                        .frame(width: 24, height: 26)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help(tr("More tools")).accessibilityLabel(tr("More tools"))
                .accessibilityValue(frequent.contains(model.tool) ? "" : tr(model.tool.label))
            }
            Divider().frame(height: 18)
            ColorPicker(tr("Annotation color"), selection: $model.color).labelsHidden().help(tr("Annotation color"))
            Slider(value: $model.lineWidth, in: 1...12)
                .frame(width: 58).help(tr("Line width")).accessibilityLabel(tr("Line width"))
            Spacer(minLength: 2)
            Button { model.undoAnnotation() } label: { Image(systemName: "arrow.uturn.backward").frame(width: 22, height: 24) }
                .disabled(!model.document.canUndo).help(tr("Undo")).accessibilityLabel(tr("Undo"))
            Button { model.redoAnnotation() } label: { Image(systemName: "arrow.uturn.forward").frame(width: 22, height: 24) }
                .disabled(!model.document.canRedo).help(tr("Redo")).accessibilityLabel(tr("Redo"))
            Divider().frame(height: 18)
            Button { adjusting.toggle() } label: { Image(systemName: "slider.horizontal.3").frame(width: 24, height: 24) }
                .buttonStyle(CaptureToolbarButtonStyle(selected: !model.document.imageAdjustments.isDefault))
                .help(tr("Adjust image colors")).accessibilityLabel(tr("Adjust image colors"))
                .popover(isPresented: $adjusting, arrowEdge: .bottom) {
                    CaptureImageAdjustmentControls(model: model).disabled(model.locked).padding(Theme.Space.s).fixedSize()
                }
            Button { framing.toggle() } label: { Image(systemName: "photo.artframe").frame(width: 24, height: 24) }
                .buttonStyle(CaptureToolbarButtonStyle(selected: model.document.backdrop != nil))
                .help(tr("Add a background")).accessibilityLabel(tr("Add a background"))
                .popover(isPresented: $framing, arrowEdge: .bottom) {
                    CaptureBackdropControls(model: model).disabled(model.locked).padding(Theme.Space.m).fixedSize()
                }
            Menu {
                transform(.rotateClockwise, "Rotate clockwise", "rotate.right")
                transform(.rotateCounterclockwise, "Rotate counterclockwise", "rotate.left")
                Divider()
                transform(.flipHorizontal, "Flip horizontally", "arrow.left.and.right.righttriangle.left.righttriangle.right")
                transform(.flipVertical, "Flip vertically", "arrow.up.and.down.righttriangle.up.righttriangle.down")
            } label: { Image(systemName: "rotate.right").frame(width: 22, height: 24) }
            .menuStyle(.borderlessButton).fixedSize()
            .help(tr("Rotate clockwise") + " / " + tr("Flip horizontally"))
            .accessibilityLabel(tr("Rotate clockwise") + " / " + tr("Flip horizontally"))
        }
    }

    private func transform(_ operation: CaptureImageTransform, _ title: String, _ symbol: String) -> some View {
        Button {
            do { try model.transformImage(operation) } catch { model.error = tr(error.localizedDescription) }
        } label: { Label(tr(title), systemImage: symbol) }
    }
}

/// What belongs to the floating pin rather than to the picture in it.
struct CapturePinOptions: View {
    @ObservedObject var model: CaptureEditorModel
    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            TextField(tr("Pin title"), text: $model.pinTitle).textFieldStyle(.roundedBorder)
            Toggle(tr("Lock pin"), isOn: $model.locked)
            Toggle(tr("Pin shadow"), isOn: $model.shadow)
            Toggle(tr("Mouse passthrough"), isOn: $model.mousePassthrough)
            Text(tr("Temporary mode. Restore interaction from the capture menu or Pin groups and history."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let show = model.showPinLibrary { Button(tr("Pin groups and history"), action: show) }
        }
        .padding(Theme.Space.m).frame(width: 250, alignment: .leading)
    }
}

/// Native selection and rollover colors remain readable on both pin-window appearances.
struct CaptureToolbarButtonStyle: ButtonStyle {
    var selected = false
    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, selected: selected)
    }
    private struct Face: View {
        let configuration: ButtonStyleConfiguration
        let selected: Bool
        @Environment(\.isEnabled) private var enabled
        @State private var hovered = false

        var body: some View {
            configuration.label
                .foregroundStyle(Color(nsColor: enabled ? (selected ? .alternateSelectedControlTextColor : .labelColor) : .disabledControlTextColor))
                .background {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(selected ? Color(nsColor: .selectedContentBackgroundColor) :
                              Color.primary.opacity(enabled ? (configuration.isPressed ? 0.18 : hovered ? 0.09 : 0) : 0))
                }
                .contentShape(Rectangle())
                .onHover { hovered = $0 }
        }
    }
}

extension CaptureTool {
    var label: String {
        switch self {
        case .move: return "Move / view";case .select:return "Select annotation"; case .rectangle: return "Rectangle"; case .ellipse: return "Ellipse"
        case .line: return "Line"; case .arrow: return "Arrow"; case .pencil: return "Pencil"
        case .highlight: return "Highlighter"; case .redact: return "Opaque redaction"; case .text: return "Text"
        case .mosaic:return "Mosaic";case .blur:return "Blur";case .eraser:return "Brush eraser";case .eraserRect:return "Rectangle eraser";case .spotlight:return "Spotlight";case .magnifier:return "Magnifier";case .watermark:return "Tiled watermark";case .number: return "Sequence number"; case .crop: return "Crop (flattens annotations)"
        }
    }
    var symbol: String {
        switch self {
        case .move: return "hand.draw";case .select:return "cursorarrow"; case .rectangle: return "rectangle"; case .ellipse: return "circle"
        case .line: return "line.diagonal"; case .arrow: return "arrow.up.right"; case .pencil: return "pencil.tip"
        case .highlight: return "highlighter"; case .redact: return "square.fill"; case .text: return "textbox"
        case .mosaic:return "square.grid.3x3.fill";case .blur:return "drop.halffull";case .eraser:return "eraser";case .eraserRect:return "eraser.fill";case .spotlight:return "light.beacon.max";case .magnifier:return "plus.magnifyingglass";case .watermark:return "text.badge.checkmark";case .number: return "1.circle"; case .crop: return "crop"
        }
    }
}

struct CaptureCanvas: NSViewRepresentable {
    @ObservedObject var model: CaptureEditorModel
    func makeNSView(context: Context) -> Canvas { Canvas(model: model) }
    func updateNSView(_ view: Canvas, context: Context) { view.model = model;view.reconcileConnectedLine();view.reconcileColorProbe();view.updateOCRAccessibility();view.needsDisplay = true }
    final class Canvas: NSView {
        var model: CaptureEditorModel {didSet {if oldValue !== model {renderCache.remove(owner:cacheOwner);bindExportGeometry()}}}
        private let renderCache:CaptureRenderCache
        private let cacheOwner=UUID()
        private let render:(CaptureDocument,CaptureAnnotation?,[Int:CaptureAnnotation])throws->CGImage
        private var windowObservers:[NSObjectProtocol]=[]
        var colorOptionHeld=false
        var colorShiftHeld=false
        var colorProbeWasActive=false
        var colorProbeImage:CGImage?
        var colorProbeRevision:Int?
        var colorProbeSource:ObjectIdentifier?
        var draft: CaptureAnnotation?
        var connectedLineVertices:[CGPoint]=[]
        var connectedLineRevision:Int?
        var connectedLineOwner:ObjectIdentifier?
        var connectedLineTracking:NSTrackingArea?
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let connectedLineTracking {removeTrackingArea(connectedLineTracking)}
            let area=NSTrackingArea(rect:.zero,options:[.mouseMoved,.activeInKeyWindow,.inVisibleRect,.enabledDuringMouseDrag],owner:self,userInfo:nil)
            addTrackingArea(area);connectedLineTracking=area
        }
        override func mouseMoved(with event:NSEvent) {if handleColorProbePointer(event) {return};if !updateConnectedLinePreview(event) {super.mouseMoved(with:event)}}
        override func flagsChanged(with event:NSEvent) {
            updateColorProbeModifiers(event,cycleShift:true)
            if colorProbeActive,let window {_=sampleImageColor(at:convert(window.mouseLocationOutsideOfEventStream,from:nil))}
            super.flagsChanged(with:event)
        }
        override func rightMouseDown(with event:NSEvent) {
            reconcileConnectedLine()
            if !connectedLineVertices.isEmpty {finishConnectedLine();return}
            super.rightMouseDown(with:event)
        }
        var cropDragStart:CGPoint?
        var cropDragOriginal:CGRect?
        var cropResizing=false
        var cropGestureRevision:Int?
        var pan:CGPoint { get { model.pan } set { model.pan=newValue } }
        var lastDrag: CGPoint?
        var selectionStart:CGPoint?
        var selectionOriginal:[Int:CaptureAnnotation]=[:]
        var selectionPreview:[Int:CaptureAnnotation]=[:]
        var selectionBounds:CGRect?
        var selectionRevision:Int?
        var selectionMoved=false
        var marqueeStart:CGPoint?
        var marqueeRect:CGRect?
        var marqueeBaseline:Set<Int>=[]
        var resizing=false
        var endpointIndex:Int?
        var ocrDragStart:CGPoint?
        var ocrBaseline:Set<Int>=[]
        var ocrAccessibilityElements:[CaptureOCRAccessibilityElement]=[]
        var ocrAccessibilitySnapshot:[CaptureTextSegment]=[]
        var ocrAccessibilityText=""
        override func isAccessibilityElement() -> Bool {model.selectingOCRText}
        override func accessibilityRole() -> NSAccessibility.Role? {.group}
        override func accessibilityLabel() -> String? {tr("Recognized text regions")}
        override func accessibilityChildren() -> [Any]? {
            updateOCRAccessibility();return ocrAccessibilityElements
        }
        func updateOCRAccessibility() {
            guard model.selectingOCRText else {ocrAccessibilityElements=[];ocrAccessibilitySnapshot=[];ocrAccessibilityText="";return}
            if ocrAccessibilitySnapshot != model.ocrSegments || ocrAccessibilityText != model.recognition {
                ocrAccessibilitySnapshot=model.ocrSegments;ocrAccessibilityText=model.recognition
                ocrAccessibilityElements=model.ocrSegments.indices.compactMap {index in
                    let item=model.ocrSegments[index]
                    guard let range=Range(item.range,in:model.recognition) else {return nil}
                    return CaptureOCRAccessibilityElement(canvas:self,index:index,segment:item,label:String(model.recognition[range]))
                }
            }
            for item in ocrAccessibilityElements {
                let rect=model.ocrRect(item.index),s=scale
                let local=CGRect(x:imageRect.minX+rect.minX*s,y:imageRect.minY+rect.minY*s,width:rect.width*s,height:rect.height*s).intersection(bounds)
                item.setAccessibilityFrame(NSAccessibility.screenRect(fromView:self,rect:local.isNull ? .zero : local))
                item.setAccessibilityValue(NSNumber(value:model.selectedOCRSegments.contains(item.index)))
            }
        }
        init(model:CaptureEditorModel,cache:CaptureRenderCache = .shared,
             render:@escaping(CaptureDocument,CaptureAnnotation?,[Int:CaptureAnnotation])throws->CGImage={try $0.rendered(adding:$1,replacements:$2)}) {
            self.model=model;self.renderCache=cache;self.render=render;super.init(frame:.zero);bindExportGeometry()
        }
        deinit {
            for observer in windowObservers {NotificationCenter.default.removeObserver(observer)}
            renderCache.remove(owner:cacheOwner)
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow();renderCache.remove(owner:cacheOwner);clearColorProbeImage();colorOptionHeld=false;colorShiftHeld=false;colorProbeWasActive=model.pickingImageColor
            for observer in windowObservers {NotificationCenter.default.removeObserver(observer)};windowObservers=[]
            guard let window else {return}
            window.acceptsMouseMovedEvents=true
            for name in [NSWindow.didChangeOcclusionStateNotification,NSWindow.willCloseNotification,NSWindow.didResignKeyNotification] {
                windowObservers.append(NotificationCenter.default.addObserver(forName:name,object:window,queue:.main) { [weak self] note in
                    MainActor.assumeIsolated {
                        guard let self else{return}
                        if note.name == NSWindow.didResignKeyNotification {
                            self.clearColorProbeImage();self.colorOptionHeld=false;self.colorShiftHeld=false;self.colorProbeWasActive=self.colorProbeActive;return
                        }
                        if note.name == NSWindow.willCloseNotification || self.window?.isVisible != true || self.window?.occlusionState.contains(.visible) != true {
                            self.renderCache.remove(owner:self.cacheOwner);self.dragBase=nil;self.clearColorProbeImage()
                        }
                    }
                })
            }
        }
        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance();renderCache.remove(owner:cacheOwner);clearColorProbeImage();if model.pickedImagePixel != nil {model.pickedImagePixel=nil};needsDisplay=true
        }
        func confirmedImage() throws -> CGImage {
            try renderCache.image(owner:cacheOwner,source:ObjectIdentifier(model),revision:model.revision) {try render(model.document,nil,[:])}
        }
        func renderedImage() throws -> CGImage {
            reconcileColorProbe()
            if colorProbeActive,let colorProbeImage {return colorProbeImage}
            reconcileConnectedLine()
            let preview=draft?.tool == .crop ? nil : draft
            let replacements=model.tool == .select && !model.locked && selectionRevision == model.revision ? selectionPreview : [:]
            if preview != nil || !replacements.isEmpty {return try render(model.document,preview,replacements)}
            return try renderCache.image(owner:cacheOwner,source:ObjectIdentifier(model),revision:model.revision) {try render(model.document,nil,[:])}
        }
        private static func readsPixelsBelow(_ tool:CaptureTool) -> Bool {
            [CaptureTool.mosaic,.blur,.eraser,.eraserRect,.magnifier,.watermark].contains(tool)
        }
        /// Everything below the lowest dragged mark, rendered once per drag.
        private var dragBase:(revision:Int,first:Int,image:CGImage)?
        /// Moving or resizing marks: the ones from the lowest dragged mark up are drawn over `dragBase`,
        /// in order. An effect among them reads the pixels below it, so that still needs a full render.
        func overlaySelection() throws -> (base:CGImage,marks:[CaptureAnnotation])? {
            reconcileColorProbe();reconcileConnectedLine()
            let marks=model.document.annotations
            guard !colorProbeActive,draft == nil,model.tool == .select,!model.locked,selectionRevision == model.revision,
                  let first=selectionPreview.keys.min(),marks.indices.contains(first),
                  !marks[first...].contains(where:{Self.readsPixelsBelow($0.tool)}) else {return nil}
            if dragBase?.revision != model.revision || dragBase?.first != first {
                let below=CaptureDocument(image:model.document.image,annotations:Array(marks[..<first]),imageAdjustments:model.document.imageAdjustments)
                dragBase=(model.revision,first,try render(below,nil,[:]))
            }
            guard let base=dragBase?.image else {return nil}
            return (base,(first..<marks.count).map {selectionPreview[$0] ?? marks[$0]})
        }
        /// A draft that only paints over the image can be drawn on the cached composite. Effects read
        /// the pixels below them at full size, so they still need a render.
        func overlayDraft() -> CaptureAnnotation? {
            reconcileColorProbe();reconcileConnectedLine()
            guard !colorProbeActive,selectionPreview.isEmpty,let draft,draft.tool != .crop,!Self.readsPixelsBelow(draft.tool) else {return nil}
            return draft
        }
        func bindExportGeometry() {
            model.revealAnnotation = { [weak self, weak source = model] rect in
                guard let self, let source, model === source, scale.isFinite, scale > 0, !bounds.isEmpty else { return }
                let target = CGRect(x: imageRect.minX + rect.minX * scale, y: imageRect.minY + rect.minY * scale,
                                    width: rect.width * scale, height: rect.height * scale)
                let visible = bounds.insetBy(dx: 8, dy: 8)
                guard !visible.contains(target) else { return }
                let dx = target.minX < visible.minX || target.maxX > visible.maxX ? visible.midX - target.midX : 0
                let dy = target.minY < visible.minY || target.maxY > visible.maxY ? visible.midY - target.midY : 0
                if dx != 0 || dy != 0 { pan = CGPoint(x: pan.x + dx, y: pan.y + dy) }
            }
            model.imageDisplayScale={ [weak self,weak source=model] in
                guard let self,let source,self.model === source,self.scale.isFinite,self.scale>0 else{return nil}
                return self.scale
            }
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
        override var acceptsFirstResponder: Bool { true }
        var scale: CGFloat { min(bounds.width/model.document.size.width, bounds.height/model.document.size.height)*model.zoom }
        var imageRect: CGRect {
            let s = model.document.size; return CGRect(x: (bounds.width-s.width*scale)/2+pan.x, y: (bounds.height-s.height*scale)/2+pan.y, width: s.width*scale, height: s.height*scale)
        }
        func point(_ event: NSEvent) -> CGPoint {
            let p = convert(event.locationInWindow, from: nil), rect = imageRect
            return CGPoint(x: min(model.document.size.width, max(0, (p.x-rect.minX)/scale)), y: min(model.document.size.height, max(0, (p.y-rect.minY)/scale)))
        }
        override func draw(_ dirtyRect: NSRect) {
            NSColor.windowBackgroundColor.setFill(); bounds.fill()
            guard scale > 0, let ctx = NSGraphicsContext.current?.cgContext else { return }
            ctx.saveGState();ctx.clip(to:bounds)
            ctx.translateBy(x: imageRect.minX, y: imageRect.minY); ctx.scaleBy(x: scale, y: scale)
            do {
                let page=CGRect(origin:.zero,size:model.document.size)
                if let overlay=overlayDraft() {
                    ctx.draw(try confirmedImage(),in:page)
                    ctx.saveGState();defer{ctx.restoreGState()}
                    ctx.clip(to:page);try CaptureDocument.draw(overlay,in:ctx)
                } else if let drag=try overlaySelection() {
                    ctx.draw(drag.base,in:page)
                    ctx.saveGState();defer{ctx.restoreGState()}
                    ctx.clip(to:page);for mark in drag.marks {try CaptureDocument.draw(mark,in:ctx)}
                } else {ctx.draw(try renderedImage(),in:page)}
            } catch {
                ctx.setFillColor(NSColor.black.cgColor);ctx.fill(CGRect(origin:.zero,size:model.document.size))
                let message=tr(error.localizedDescription)
                DispatchQueue.main.async { [weak model] in if model?.error != message { model?.error=message } }
            }
            let selected=model.selectedAnnotations.sorted().compactMap { index -> CaptureAnnotation? in
                guard model.document.annotations.indices.contains(index) else{return nil}
                return !model.locked && selectionRevision == model.revision ? selectionPreview[index] ?? model.document.annotations[index] : model.document.annotations[index]
            }
            if model.selectingOCRText {
                for index in model.ocrSegments.indices {
                    let rect=model.ocrRect(index)
                    if model.selectedOCRSegments.contains(index) {ctx.setFillColor(NSColor.selectedTextBackgroundColor.withAlphaComponent(0.35).cgColor);ctx.fill(rect)}
                    ctx.setStrokeColor(NSColor.systemBlue.withAlphaComponent(0.35).cgColor);ctx.setLineWidth(0.5/scale);ctx.stroke(rect)
                }
            }
            if let first=selected.first {
                let rect=selected.dropFirst().reduce(first.bounds){$0.union($1.bounds)}
                ctx.setStrokeColor(NSColor.systemBlue.cgColor);ctx.setLineWidth(1/scale);ctx.setLineDash(phase:0,lengths:[4/scale,3/scale]);ctx.stroke(rect);ctx.setLineDash(phase:0,lengths:[])
                if selected.count > 1 {for item in selected {ctx.stroke(item.bounds)}}
                ctx.setFillColor(NSColor.systemBlue.cgColor)
                if selected.count == 1,[CaptureTool.line,.arrow].contains(first.tool),let a=first.points.first,let b=first.points.last {
                    for p in (first.tool == .line ? first.points : [a,b]) {ctx.fillEllipse(in:CGRect(x:p.x-5/scale,y:p.y-5/scale,width:10/scale,height:10/scale))}
                } else {ctx.fill(CGRect(x:rect.maxX-4/scale,y:rect.maxY-4/scale,width:8/scale,height:8/scale))}
            }
            if let rect=marqueeRect {ctx.setFillColor(NSColor.systemBlue.withAlphaComponent(0.12).cgColor);ctx.fill(rect);ctx.setStrokeColor(NSColor.systemBlue.cgColor);ctx.setLineWidth(1/scale);ctx.stroke(rect)}
            if model.tool == .crop,let rect=model.cropSelection {
                ctx.setStrokeColor(NSColor.systemBlue.cgColor);ctx.setLineWidth(2/scale);ctx.stroke(rect)
                ctx.setFillColor(NSColor.systemBlue.cgColor);ctx.fill(CGRect(x:rect.maxX-4/scale,y:rect.maxY-4/scale,width:8/scale,height:8/scale))
            }
            if let draft {
                if draft.tool == .crop, let start = draft.points.first, let end = draft.points.last {
                    ctx.setStrokeColor(NSColor.systemBlue.cgColor); ctx.setLineWidth(2/scale)
                    ctx.stroke(CGRect(x: min(start.x,end.x), y: min(start.y,end.y), width: abs(end.x-start.x), height: abs(end.y-start.y)))
                }
            }
            ctx.restoreGState();drawColorProbe(in:ctx)
        }
        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            if handleColorProbePointer(event) {return}
            if handleConnectedLineClick(event) {return}
            cancelSelectionGesture();draft=nil;cropDragStart=nil;cropDragOriginal=nil;cropGestureRevision=model.revision
            ocrDragStart=nil;ocrBaseline=[]
            if model.selectingOCRText,scale > 0 {
                let p=point(event);ocrDragStart=p;ocrBaseline=event.modifierFlags.contains(.shift) ? model.selectedOCRSegments : []
                let hits=Set(model.ocrSegments.indices.filter{model.ocrRect($0).contains(p)})
                model.selectedOCRSegments=event.modifierFlags.contains(.shift) ? ocrBaseline.symmetricDifference(hits) : hits
                needsDisplay=true;return
            }
            if model.locked || scale <= 0 { return }
            if model.tool == .crop,let rect=model.cropSelection {
                let p=point(event)
                cropResizing=hypot(p.x-rect.maxX,p.y-rect.maxY) <= 10/scale
                if cropResizing || rect.contains(p) {
                    cropDragStart=p;cropDragOriginal=rect;return
                }
                model.cropSelection=nil
            }
            if model.tool == .select {
                guard imageRect.contains(convert(event.locationInWindow,from:nil)) else{return}
                let p=point(event)
                let additive=event.modifierFlags.contains(.shift)
                let items=model.selectedAnnotations.sorted().map{model.document.annotations[$0]}
                if !additive,event.clickCount == 2,let hit=model.document.hitTest(p,tolerance:5/scale),model.document.annotations[hit].tool == .arrow {
                    model.selectAnnotation(hit);model.arrowCommentEditingID=UUID();needsDisplay=true;return
                }
                if let first=items.first,!additive {
                    if items.count == 1,[CaptureTool.line,.arrow].contains(first.tool),first.points.count >= 2 {
                        let indices=first.tool == .line ? Array(first.points.indices) : [0,first.points.count-1]
                        endpointIndex=indices.min{hypot(p.x-first.points[$0].x,p.y-first.points[$0].y)<hypot(p.x-first.points[$1].x,p.y-first.points[$1].y)}
                        if let index=endpointIndex,hypot(p.x-first.points[index].x,p.y-first.points[index].y)>10/scale {endpointIndex=nil}
                    } else {
                        let bounds=items.dropFirst().reduce(first.bounds){$0.union($1.bounds)}
                        resizing=hypot(p.x-bounds.maxX,p.y-bounds.maxY) < 10/scale
                    }
                }
                if !resizing && endpointIndex == nil {
                    if let hit=model.document.hitTest(p,tolerance:5/scale) {
                        if additive {
                            var indices=model.selectedAnnotations
                            if indices.contains(hit) {indices.remove(hit)} else {indices.insert(hit)}
                            model.selectAnnotations(indices)
                            if !indices.contains(hit) {needsDisplay=true;return}
                        } else if !model.selectedAnnotations.contains(hit) {model.selectAnnotation(hit)}
                    } else {
                        marqueeStart=p;marqueeBaseline=additive ? model.selectedAnnotations : []
                        model.selectAnnotations(marqueeBaseline);needsDisplay=true;return
                    }
                }
                selectionStart=p;selectionRevision=model.revision
                selectionOriginal=Dictionary(uniqueKeysWithValues:model.selectedAnnotations.map{($0,model.document.annotations[$0])})
                if let first=selectionOriginal.values.first {selectionBounds=selectionOriginal.values.dropFirst().reduce(first.bounds){$0.union($1.bounds)}}
                needsDisplay=true;return
            }
            model.selectedAnnotation=nil
            if model.tool == .move {
                if event.clickCount == 2 { model.zoom = 1; pan = .zero; needsDisplay = true }
                lastDrag = convert(event.locationInWindow, from: nil); return
            }
            guard imageRect.contains(convert(event.locationInWindow, from: nil)) else { return }
            let p = point(event)
            var options=model.annotationOptions;options.arrowComment=""
            if model.tool == .number {
                guard (1...3999).contains(model.nextSequenceNumber) else {model.error=tr("Use a sequence number from 1 to 3999.");return}
                options.numberValue=model.nextSequenceNumber
            }
            let text=model.tool == .number ? options.numberFormat.label(model.nextSequenceNumber) : model.text
            draft = CaptureAnnotation(tool: model.tool, points: [p,p], color: NSColor(model.color), width: model.lineWidth, text: text,options:options)
            needsDisplay = true
        }
        override func mouseDragged(with event: NSEvent) {
            if handleColorProbePointer(event) {return}
            if updateConnectedLinePreview(event) {return}
            if model.selectingOCRText,let start=ocrDragStart {
                let p=point(event),rect=CGRect(x:min(start.x,p.x),y:min(start.y,p.y),width:max(1,abs(p.x-start.x)),height:max(1,abs(p.y-start.y)))
                model.selectedOCRSegments=ocrBaseline.union(model.ocrSegments.indices.filter{rect.intersects(model.ocrRect($0))})
                needsDisplay=true;return
            }
            guard !model.locked else{return}
            if model.tool == .crop,cropGestureRevision == model.revision,let start=cropDragStart,let original=cropDragOriginal {
                let p=point(event)
                if cropResizing {model.setCropSelection(CGRect(x:original.minX,y:original.minY,width:max(1,original.width+p.x-start.x),height:max(1,original.height+p.y-start.y)))}
                else {model.moveCrop(from:original,dx:p.x-start.x,dy:p.y-start.y)}
                needsDisplay=true;return
            }
            if model.tool == .select,let start=marqueeStart {
                let p=point(event),rect=CGRect(x:min(start.x,p.x),y:min(start.y,p.y),width:abs(p.x-start.x),height:abs(p.y-start.y))
                marqueeRect=rect
                model.selectAnnotations(marqueeBaseline.union(model.document.annotations.indices.filter{rect.intersects(model.document.annotations[$0].bounds)}))
                needsDisplay=true;return
            }
            if model.tool == .select,let start=selectionStart,let bounds=selectionBounds,selectionRevision == model.revision,Set(selectionOriginal.keys) == model.selectedAnnotations {
                let p=point(event)
                selectionMoved=selectionMoved || hypot(p.x-start.x,p.y-start.y) > 0.5/scale
                let target=CGRect(x:bounds.minX,y:bounds.minY,width:max(1,bounds.width+p.x-start.x),height:max(1,bounds.height+p.y-start.y))
                if let endpointIndex {
                    selectionPreview=selectionOriginal.mapValues {original in
                        var result=original
                        let fixed=original.points[endpointIndex == 0 ? 1 : endpointIndex-1]
                        result.points[endpointIndex]=event.modifierFlags.contains(.shift) ? CaptureAnnotation.snappedEndpoint(from:fixed,to:p,inside:model.document.size) : p
                        return result
                    }
                } else {selectionPreview=selectionOriginal.mapValues {resizing ? $0.resized(from:bounds,to:target) : $0.moved(dx:p.x-start.x,dy:p.y-start.y)}}
                needsDisplay=true;return
            }
            if model.tool == .move, let lastDrag {
                let next = convert(event.locationInWindow, from: nil)
                pan.x += next.x-lastDrag.x; pan.y += next.y-lastDrag.y; self.lastDrag = next
                needsDisplay = true; return
            }
            guard draft != nil else { return }
            if model.tool == .pencil || model.tool == .eraser { draft?.points.append(point(event)) }
            else {
                var p=point(event)
                if event.modifierFlags.contains(.shift),[CaptureTool.line,.arrow,.number].contains(model.tool),let start=draft?.points.first {
                    p=CaptureAnnotation.snappedEndpoint(from:start,to:p,inside:model.document.size)
                }
                draft?.points[1]=p
            }
            needsDisplay = true
        }
        override func mouseUp(with event: NSEvent) {
            if handleColorProbePointer(event) {return}
            reconcileConnectedLine()
            if model.tool == .line,model.connectedLine {return}
            lastDrag = nil
            if cropDragStart != nil {cropDragStart=nil;cropDragOriginal=nil;needsDisplay=true;return}
            if ocrDragStart != nil {ocrDragStart=nil;ocrBaseline=[];needsDisplay=true;return}
            if selectionStart != nil || marqueeStart != nil {
                if !model.locked,model.tool == .select,selectionMoved,selectionRevision == model.revision,Set(selectionOriginal.keys) == model.selectedAnnotations {
                    model.document.replaceAnnotations(selectionPreview)
                }
                cancelSelectionGesture();needsDisplay=true;return
            }
            guard !model.locked else {draft=nil;needsDisplay=true;return}
            guard let item = draft else { return }; draft = nil
            if item.tool == .select { return }
            if item.tool == .crop, let a = item.points.first, let b = item.points.last {
                if model.tool == .crop,cropGestureRevision == model.revision {model.setCropSelection(CGRect(x:min(a.x,b.x),y:min(a.y,b.y),width:abs(a.x-b.x),height:abs(a.y-b.y)))}
            } else if ![CaptureTool.text,.watermark].contains(item.tool) || !item.text.isEmpty {
                model.document.append(item)
                if item.tool == .number {model.nextSequenceNumber=(item.options.numberValue ?? model.nextSequenceNumber)+1}
            }
            needsDisplay = true
        }
        override func keyDown(with event:NSEvent) {
            if handleColorProbeKey(event) {return}
            if handleConnectedLineKey(event) {return}
            if model.tool == .crop {
                if event.keyCode == 53 {model.cropSelection=nil;draft=nil;cropDragStart=nil;cropDragOriginal=nil;needsDisplay=true;return}
                if !model.locked,let rect=model.cropSelection {
                    if event.keyCode == 36 || event.keyCode == 76 {model.commitCrop();needsDisplay=true;return}
                    if [123,124,125,126].contains(event.keyCode),event.modifierFlags.intersection([.command,.control,.option]).isEmpty {
                        let step:CGFloat=event.modifierFlags.contains(.shift) ? 10 : 1
                        model.moveCrop(from:rect,dx:event.keyCode == 123 ? -step : event.keyCode == 124 ? step : 0,dy:event.keyCode == 125 ? -step : event.keyCode == 126 ? step : 0)
                        needsDisplay=true;return
                    }
                }
            }
            if model.selectingOCRText {
                if event.keyCode == 53 {model.selectingOCRText=false;ocrDragStart=nil;ocrBaseline=[];needsDisplay=true;return}
                if event.modifierFlags.contains(.command),event.keyCode == 0 {model.selectedOCRSegments=Set(model.ocrSegments.indices);needsDisplay=true;return}
                if event.modifierFlags.contains(.command),event.keyCode == 8 {model.copyOCRText();return}
                if event.keyCode == 51 || event.keyCode == 117 {return}
            }
            if event.keyCode == 53 {cancelSelectionGesture();draft=nil;model.selectAnnotations([]);needsDisplay=true}
            else if event.keyCode == 0,event.modifierFlags.contains(.command) {model.selectAllAnnotations();needsDisplay=true}
            else if event.keyCode == 51 || event.keyCode == 117 {cancelSelectionGesture();model.deleteSelected();needsDisplay=true}
            else { super.keyDown(with:event) }
        }
        func cancelSelectionGesture() {
            selectionStart=nil;selectionOriginal=[:];selectionPreview=[:];selectionBounds=nil;selectionRevision=nil
            selectionMoved=false;resizing=false;endpointIndex=nil;marqueeStart=nil;marqueeRect=nil;marqueeBaseline=[];dragBase=nil
        }
        override func scrollWheel(with event: NSEvent) {
            guard !model.locked else { return }
            model.zoom = min(4, max(0.25, model.zoom*exp(event.scrollingDeltaY*0.015)))
        }
    }
}
