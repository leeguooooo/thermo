import AppKit
import CaptureCore
import SwiftUI
import ThermoL10n

struct CaptureAnnotationControls:View {
    @ObservedObject var model:CaptureEditorModel
    @FocusState private var arrowCommentFocused:Bool
    @State private var showingObjects = false
    private var tool:CaptureTool {
        if let index=model.selectedAnnotation,model.document.annotations.indices.contains(index) { return model.document.annotations[index].tool }
        return model.tool
    }
    var body:some View {
        VStack(spacing:6) {
            if !model.document.annotations.isEmpty {
                HStack {
                    Button {
                        showingObjects = true
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "square.3.layers.3d")
                            Text(model.selectedAnnotation.map { "#\($0+1) " + tr(model.document.annotations[$0].tool.label) } ?? tr("Annotation objects"))
                                .lineLimit(1)
                            Text("\(model.document.annotations.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            Image(systemName: "chevron.down").font(.caption2)
                        }
                    }
                    .accessibilityLabel(tr("Annotation objects")).accessibilityIdentifier("capture-annotation-list")
                    .popover(isPresented: $showingObjects) {
                        CaptureAnnotationBrowser(model: model, done: { showingObjects = false })
                    }
                    Menu {
                        Button(tr("Select all")) { model.selectAllAnnotations() }
                        Button(tr("No selection")) { model.selectAnnotation(nil) }.disabled(model.selectedAnnotations.isEmpty)
                        Divider()
                        Button(tr("Clear annotations")) { model.document.clearAnnotations(); model.selectedAnnotation = nil }
                    } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help(tr("More actions")).accessibilityLabel(tr("More actions"))
                    Spacer()
                    if !model.selectedAnnotations.isEmpty {
                        Button { model.deleteSelected() } label: { Label(tr("Delete selected annotations"), systemImage: "trash") }
                            .buttonStyle(.borderless).disabled(model.locked)
                    }
                }.controlSize(.small).padding(.top,6)
            }
            if [.mosaic,.blur,.spotlight,.magnifier,.watermark].contains(tool) { HStack {
                if tool == .mosaic || tool == .blur {
                    Text(tr(tool == .mosaic ? "Mosaic block size" : "Blur radius"))
                    Slider(value:$model.annotationOptions.strength,in:1...128).frame(width:160)
                }
                if tool == .magnifier {
                    Text(tr("Magnification"));Slider(value:$model.annotationOptions.zoom,in:1...8).frame(width:130)
                }
                if [.spotlight,.magnifier].contains(tool) { Toggle(tr("Ellipse region"),isOn:$model.annotationOptions.ellipse) }
                if [.spotlight,.watermark].contains(tool) {
                    Text(tr("Effect opacity"));Slider(value:$model.annotationOptions.opacity,in:0...1).frame(width:100)
                }
                if tool == .watermark { Text(tr("Watermark angle"));Slider(value:$model.annotationOptions.angle,in:-90...90).frame(width:100) }
                Spacer()
            } }
            if [.line,.arrow,.number].contains(tool) {CaptureAnnotationStyleControls(model:model,tool:tool)}
            if model.tool == .line,model.connectedLine {
                Text(tr("Click to add vertices. Double-click, right-click or Return finishes; Backspace removes a vertex; Esc cancels. Hold Shift for 45° directions.")).font(.caption).foregroundStyle(.secondary)
            }
            if model.selectedAnnotation != nil,tool == .arrow {
                TextField(tr("Arrow comment"),text:Binding(get:{model.annotationOptions.arrowComment},set:{model.annotationOptions.arrowComment=String($0.prefix(2000))}))
                    .textFieldStyle(.roundedBorder).focused($arrowCommentFocused)
                    .onChange(of:model.arrowCommentEditingID) {_ in arrowCommentFocused=true}
            }
            if model.tool == .select {
                Text(tr(model.selectedAnnotation != nil && [CaptureTool.line,.arrow].contains(tool) ? "Drag an endpoint to adjust direction; Shift snaps to 45°. Drag the body to move. Double-click an arrow to edit its comment." : "Shift-click or drag a box to select multiple annotations. Drag to move; drag the corner to resize.")).font(.caption).foregroundStyle(.secondary)
            }
            if model.selectedAnnotation != nil,([CaptureTool.text,.watermark].contains(tool) || (tool == .number && model.annotationOptions.numberValue == nil)) { TextField(tr("Annotation text"),text:$model.text).textFieldStyle(.roundedBorder) }
        }.padding(.horizontal,10)
            .onChange(of:model.color) { _ in model.applySelectedStyle() }
            .onChange(of:model.lineWidth) { _ in model.applySelectedStyle() }
            .onChange(of:model.text) { _ in model.applySelectedStyle() }
            .onChange(of:model.annotationOptions) { _ in model.applySelectedStyle() }
    }
}
