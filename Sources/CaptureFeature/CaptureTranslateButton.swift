import SwiftUI
import ThermoL10n
import Translation

/// macOS's own translation popover over the recognized text. macOS picks the languages, downloads them
/// when the person agrees, and translates on this Mac; Thermo sends nothing anywhere.
@available(macOS 14.4, *)
struct CaptureTranslateButton: View {
    let text: String
    @State private var shown = false
    var body: some View {
        Button(tr("Translate…")) { shown = true }
            .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .translationPresentation(isPresented: $shown, text: text)
    }
}
