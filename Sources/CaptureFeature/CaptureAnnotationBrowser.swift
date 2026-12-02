import AppKit
import CaptureCore
import SwiftUI
import ThermoL10n

extension CaptureEditorModel {
    func annotationDescription(at index: Int) -> String {
        let item = document.annotations[index]
        switch item.tool {
        case .arrow: return item.options.arrowComment
        case .text, .watermark: return item.text
        case .number: return item.numberLabel
        default: return ""
        }
    }

    func matchingAnnotations(_ query: String) -> [Int] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if needle.first == "#", let number = Int(needle.dropFirst()), number > 0 {
            return document.annotations.indices.contains(number - 1) ? [number - 1] : []
        }
        return document.annotations.indices.reversed().filter { index in
            guard !needle.isEmpty else { return true }
            let tool = document.annotations[index].tool
            let number = document.annotations[index].options.numberValue.map(String.init) ?? ""
            return ["#\(index + 1)", tr(tool.label), tool.rawValue, annotationDescription(at: index), number]
                .contains { $0.localizedCaseInsensitiveContains(needle) }
        }
    }

    func locateAnnotation(at index: Int, revision expected: Int) {
        guard featureEnabled(), !locked, revision == expected, document.annotations.indices.contains(index) else { return }
        pickingImageColor = false
        tool = .select
        selectAnnotation(index)
        revealAnnotation?(document.annotations[index].bounds)
    }
}

struct CaptureAnnotationBrowser: View {
    @ObservedObject var model: CaptureEditorModel
    let done: () -> Void
    @State private var query = ""
    @FocusState private var searching: Bool

    var body: some View {
        let indices = model.matchingAnnotations(query)
        let revision = model.revision
        let preferred = model.selectedAnnotation.flatMap { indices.contains($0) ? $0 : nil } ?? indices.first
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(tr("Annotation objects"), systemImage: "square.3.layers.3d").font(.headline)
                Spacer()
                Text(tr("Topmost first")).font(.caption).foregroundStyle(.secondary)
            }
            TextField(tr("Find text, tool or number"), text: $query)
                .textFieldStyle(.roundedBorder).focused($searching)
                .accessibilityIdentifier("capture-annotation-search")
                .onSubmit {
                    guard let index = preferred else { return }
                    model.locateAnnotation(at: index, revision: revision)
                    done()
                }
            if indices.isEmpty {
                Text(tr("No matching items")).font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: Binding(get: { model.selectedAnnotation }, set: { index in
                    if let index { model.locateAnnotation(at: index, revision: revision) }
                })) {
                    ForEach(indices, id: \.self) { index in
                        row(index).tag(index)
                    }
                }
                .listStyle(.bordered)
            }
            HStack {
                Button(tr("No selection")) { model.selectAnnotation(nil); done() }.disabled(model.selectedAnnotations.isEmpty)
                Spacer()
                Button(tr("Done"), action: done).keyboardShortcut(.cancelAction)
                Button(tr("Locate in image")) {
                    guard let preferred else { return }
                    model.locateAnnotation(at: preferred, revision: revision)
                    done()
                }
                .keyboardShortcut(.defaultAction).disabled(preferred == nil)
            }
        }
        .padding(12).frame(width: 330, height: 315)
        .onAppear { searching = true }
    }

    private func row(_ index: Int) -> some View {
        let item = model.document.annotations[index]
        let detail = model.annotationDescription(at: index)
        let location = item.bounds
        let x = Int(min(model.document.size.width, max(0, location.midX)))
        let y = Int(min(model.document.size.height, max(0, model.document.size.height - location.midY)))
        return HStack(spacing: 8) {
            Image(systemName: item.tool.symbol).frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(detail.isEmpty ? tr(item.tool.label) : detail).lineLimit(1).truncationMode(.middle)
                HStack(spacing: 5) {
                    Text("#\(index + 1)").monospacedDigit()
                    if !detail.isEmpty { Text(tr(item.tool.label)) }
                    Text("·  \(x), \(y) px").monospacedDigit()
                }.font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 6)
            Circle().fill(Color(nsColor: item.color)).frame(width: 10, height: 10)
                .overlay(Circle().strokeBorder(.secondary, lineWidth: 0.5))
        }
        .padding(.vertical, 2).contentShape(Rectangle()).help(detail.isEmpty ? tr(item.tool.label) : detail)
    }
}
