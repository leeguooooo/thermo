import CaptureCore
import SwiftUI
import ThermoL10n

@MainActor extension CaptureEditorModel {
    func setImageAdjustments(_ next:CaptureImageAdjustments) throws {
        try requireEditable()
        guard pinContent == nil else {throw CaptureActionFailure.imageRequired}
        guard next != document.imageAdjustments else{return}
        try document.applyImageAdjustments(next)
    }
    func applyColorAction(_ action:CaptureAction) throws {
        var next=document.imageAdjustments
        switch action {
        case .grayscale:next.grayscale.toggle()
        case .invert:next.inverted.toggle()
        case .brightnessUp:next.brightness=min(20,(next.brightness*10).rounded()+1)/10
        case .brightnessDown:next.brightness=max(0,(next.brightness*10).rounded()-1)/10
        case .resetImageAdjustments:next = .init()
        default:return
        }
        try setImageAdjustments(next)
    }
}

struct CaptureImageAdjustmentControls:View {
    @ObservedObject var model:CaptureEditorModel
    private func apply(_ action:CaptureAction) {
        do {try model.applyColorAction(action);model.error=nil} catch {model.error=captureFailureMessage(error)}
    }
    private func commit(_ next:CaptureImageAdjustments) {
        do {try model.setImageAdjustments(next);model.error=nil} catch {model.error=captureFailureMessage(error)}
    }
    var body:some View {
        HStack(spacing: 6) {
            Toggle(tr("Grayscale image"),isOn:Binding(get:{model.document.imageAdjustments.grayscale},set:{value in var next=model.document.imageAdjustments;next.grayscale=value;commit(next)}))
            Toggle(tr("Invert image colors"),isOn:Binding(get:{model.document.imageAdjustments.inverted},set:{value in var next=model.document.imageAdjustments;next.inverted=value;commit(next)}))
            Divider().frame(height: 14)
            Text(tr("Image brightness"))
            HStack(spacing: 1) {
                Button { apply(.brightnessDown) } label: { Image(systemName:"minus").frame(width: 22, height: 20) }
                    .accessibilityLabel(tr("Decrease image brightness")).help(tr("Decrease image brightness"))
                    .disabled(model.document.imageAdjustments.brightness <= 0)
                Text("\(Int((model.document.imageAdjustments.brightness * 100).rounded()))%")
                    .monospacedDigit().frame(minWidth: 32)
                Button { apply(.brightnessUp) } label: { Image(systemName:"plus").frame(width: 22, height: 20) }
                    .accessibilityLabel(tr("Increase image brightness")).help(tr("Increase image brightness"))
                    .disabled(model.document.imageAdjustments.brightness >= 2)
            }
            .buttonStyle(CaptureToolbarButtonStyle())
            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 5))
            if !model.document.imageAdjustments.isDefault {
                Button { apply(.resetImageAdjustments) } label: { Image(systemName: "arrow.counterclockwise").frame(width: 22, height: 20) }
                    .buttonStyle(CaptureToolbarButtonStyle())
                    .help(tr("Reset color adjustments")).accessibilityLabel(tr("Reset color adjustments"))
            }
            Spacer()
        }.font(.caption).controlSize(.small).padding(.horizontal,10).padding(.vertical,4)
    }
}
