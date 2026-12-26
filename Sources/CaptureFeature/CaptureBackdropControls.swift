import CaptureCore
import SwiftUI
import ThermoL10n

@MainActor extension CaptureEditorModel {
    func setBackdrop(_ next:CaptureBackdrop?) throws {
        try requireEditable()
        guard pinContent == nil else {throw CaptureActionFailure.imageRequired}
        guard next != document.backdrop else{return}
        // Selected marks move with the picture; what was selected by position no longer fits.
        try document.applyBackdrop(next)
        selectAnnotations([])
    }
}

/// Every choice shows on the canvas at once, so there is no separate preview.
struct CaptureBackdropControls:View {
    @ObservedObject var model:CaptureEditorModel
    @State private var last=CaptureBackdrop()
    private var current:CaptureBackdrop {model.document.backdrop ?? last}
    private func commit(_ next:CaptureBackdrop?) {
        do {try model.setBackdrop(next);if let next {last=next};model.error=nil} catch {model.error=captureFailureMessage(error)}
    }
    private func binding<T>(_ path:WritableKeyPath<CaptureBackdrop,T>) -> Binding<T> {
        Binding(get:{current[keyPath:path]},set:{var next=current;next[keyPath:path]=$0;commit(next)})
    }
    private func name(_ fill:CaptureBackdrop.Fill) -> String {
        switch fill {
        case .white:return tr("White")
        case .gray:return tr("Light gray")
        case .dark:return tr("Dark gray")
        case .sea:return tr("Blue gradient")
        case .dusk:return tr("Orange to purple gradient")
        case .leaf:return tr("Green gradient")
        case .sand:return tr("Sand gradient")
        }
    }
    var body:some View {
        VStack(alignment:.leading,spacing:10) {
            HStack(spacing:6) {
                swatch(selected:model.document.backdrop == nil,label:tr("No background")) {
                    Image(systemName:"circle.slash").foregroundStyle(.secondary)
                } action:{commit(nil)}
                ForEach(CaptureBackdrop.Fill.allCases,id:\.self) {fill in
                    swatch(selected:model.document.backdrop?.fill == fill,label:name(fill)) {
                        Circle().fill(LinearGradient(colors:[Color(nsColor:fill.colors.0),Color(nsColor:fill.colors.1)],startPoint:.topLeading,endPoint:.bottomTrailing))
                            .overlay(Circle().strokeBorder(Color.primary.opacity(0.18)))
                    } action:{var next=current;next.fill=fill;commit(next)}
                }
            }
            HStack(spacing:12) {
                Picker(tr("Margin"),selection:binding(\.margin)) {
                    Text(tr("Narrow margin")).tag(CaptureBackdrop.Margin.small)
                    Text(tr("Medium margin")).tag(CaptureBackdrop.Margin.medium)
                    Text(tr("Wide margin")).tag(CaptureBackdrop.Margin.large)
                }.pickerStyle(.segmented).fixedSize()
                Toggle(tr("Rounded corners"),isOn:binding(\.rounded))
                Toggle(tr("Shadow"),isOn:binding(\.shadow))
            }.disabled(model.document.backdrop == nil)
        }.font(.caption).controlSize(.small)
    }
    private func swatch(selected:Bool,label:String,@ViewBuilder content:()->some View,action:@escaping()->Void) -> some View {
        Button(action:action) {
            content().frame(width:20,height:20).padding(3)
                .overlay(Circle().strokeBorder(selected ? Color.accentColor : .clear,lineWidth:2)).contentShape(Circle())
        }.buttonStyle(.plain).help(label).accessibilityLabel(label).accessibilityAddTraits(selected ? .isSelected : [])
    }
}
