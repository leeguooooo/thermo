import NativeFeatureAPI
import AppKit
import CaptureCore
import ThermoL10n

@MainActor final class CaptureSaveModel:ObservableObject {
    var featureEnabled:()->Bool = {true}
    private func checkCurrent()throws{try Task.checkCancellation();guard featureEnabled() else{throw CancellationError()}}
    static let preferenceKey="dev.thermo.capture.save.v1"
    @Published private(set) var settings=CaptureSaveSettings()
    @Published private(set) var invalidStoredSettings=false
    @Published private(set) var running=false
    @Published var issue:String?
    @Published private(set) var saved:[URL]=[]
    @Published private(set) var completed:[String]=[]
    private let write:(Data)throws->Void
    init(read:()->Data?={UserDefaults.standard.data(forKey:preferenceKey)},write:@escaping(Data)throws->Void={UserDefaults.standard.set($0,forKey:preferenceKey)}) {
        self.write=write
        if let data=read() { do { settings=try .decode(data) } catch { invalidStoredSettings=true;issue=captureFailureMessage(error) } }
    }
    @discardableResult func apply(_ value:CaptureSaveSettings) -> Bool {
        guard featureEnabled() else{issue=tr("This feature is switched off.");return false}
        do { try write(value.data());settings=value;invalidStoredSettings=false;issue=nil;return true }
        catch { issue=captureFailureMessage(error);return false }
    }
    func snapshot() throws -> CaptureSaveSettings {guard featureEnabled() else{throw NativeFeatureBusy(tr("This feature is switched off."))};guard !invalidStoredSettings else { throw CaptureSaveFailure.invalidSettings };return settings }
    /// The same immutable pixels and settings snapshot are used for every ordered step.
    func run(_ image:CGImage,scale:CGFloat=1,settings value:CaptureSaveSettings,pin:(CGImage)throws->Void,copyImage:(Data)throws->Void,copyText:(String)throws->Void,
             recognize:(CGImage)async throws->String=CaptureSaveModel.recognizeText,
             save:(CaptureDocument,CaptureSaveDestination,Double)async throws->URL={document,destination,quality in try await Task.detached(priority:.userInitiated) {try CaptureImageSave.save(document,to:destination,quality:quality)}.value}) async -> Bool {
        guard featureEnabled() else{return false}
        guard !running else { issue=tr(CaptureSaveFailure.busy.localizedDescription);return false }
        guard value.valid else { issue=tr(CaptureSaveFailure.invalidSettings.localizedDescription);return false }
        running=true;issue=nil;saved=[];completed=[];defer{running=false}
        let document=CaptureDocument(image:image,captureScale:scale)
        var pinned=false
        do {
            try checkCurrent()
            if value.autoSave { saved.append(try await save(document,value.automatic,value.quality));completed.append("automaticSave") }
            for step in value.after {
                try checkCurrent()
                switch step {
                case .copyImage:
                    // Encoding a full display takes long enough to be felt; the steps still run in order.
                    let data=try await Task.detached(priority:.userInitiated) {try document.data()}.value
                    try checkCurrent();try copyImage(data)
                case .copyText:
                    let text=try await recognize(image);try checkCurrent()
                    guard !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { throw CaptureSaveFailure.noText };try copyText(text)
                case .quickSave:saved.append(try await save(document,value.quick,value.quality))
                case .pin:try pin(image);pinned=true
                }
                completed.append(step.rawValue)
            }
            issue=nil;return true
        } catch is CancellationError { return false }
        catch {
            issue=captureFailureMessage(error)
            // Keep the captured pixels accessible on any failed chain, including a copy/save-only chain.
            if featureEnabled() && !pinned && !Task.isCancelled { do {try pin(image)} catch {issue=(issue ?? "")+"\n"+captureFailureMessage(error)} }
            return false
        }
    }
    /// Text and barcodes in the image, one per line.
    nonisolated static func recognizeText(_ image:CGImage) async throws -> String {
        try await Task.detached(priority:.userInitiated) { let result=try CaptureRecognition.recognize(image);return ([result.text]+result.codes).filter{!$0.isEmpty}.joined(separator:"\n") }.value
    }
    func quickSave(_ document:CaptureDocument,settings:CaptureSaveSettings?=nil) throws -> URL {
        guard featureEnabled() else{throw NativeFeatureBusy(tr("This feature is switched off."))}
        let value=try settings ?? snapshot(),url=try CaptureImageSave.save(document,to:value.quick,quality:value.quality);saved=[url];return url
    }
}
