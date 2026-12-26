import AppKit
import CaptureCore
import NativeFeatureAPI
import SwiftUI
import ThermoL10n
import XCTest
@testable import CaptureFeature

/// Writes the editor's states to `CAPTURE_SHOT_DIR` for review; skipped otherwise. Nothing is captured from the screen.
@MainActor final class CaptureScreenshots: XCTestCase {
    private func write(_ view: NSView, _ name: String, _ dir: String) throws {
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        view.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        // The window's own background is not part of its content view.
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState(); defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            NSColor.windowBackgroundColor.setFill(); NSRect(origin: .zero, size: view.bounds.size).fill()
        }
        view.cacheDisplay(in: view.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir + "/" + name + ".png"))
    }
    private func picture() throws -> CGImage {
        let size = CGSize(width: 1200, height: 760)
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 1200, height: 760, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(NSColor(calibratedRed: 0.93, green: 0.95, blue: 0.98, alpha: 1).cgColor); ctx.fill(CGRect(origin: .zero, size: size))
        ctx.setFillColor(NSColor.white.cgColor); ctx.fill(CGRect(x: 80, y: 80, width: 1040, height: 600))
        ctx.setFillColor(NSColor.systemBlue.cgColor); ctx.fill(CGRect(x: 120, y: 560, width: 300, height: 60))
        ctx.setFillColor(NSColor.lightGray.cgColor)
        for row in 0..<6 { ctx.fill(CGRect(x: 120, y: 140 + row * 60, width: 700 - row * 50, height: 18)) }
        return try XCTUnwrap(ctx.makeImage())
    }
    func testRender() throws {
        guard let dir = ProcessInfo.processInfo.environment["CAPTURE_SHOT_DIR"] else { throw XCTSkip("no CAPTURE_SHOT_DIR") }
        _ = NSApplication.shared
        let language = L10n.override; L10n.override = .simplifiedChinese; defer { L10n.override = language }
        func editor(_ name: String, width: CGFloat = 880, height: CGFloat = 650, dark: Bool = true, _ prepare: (CaptureEditorModel) -> Void) throws {
            let window = CaptureEditor(image: try picture(), onClose: {})
            window.window?.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.window?.setContentSize(CGSize(width: width, height: height))
            prepare(window.model)
            try write(try XCTUnwrap(window.window?.contentView), name, dir)
            window.close()
        }
        let arrow = CaptureAnnotation(tool: .arrow, points: [CGPoint(x: 700, y: 500), CGPoint(x: 440, y: 590)])
        try editor("editor-move") { _ in }
        try editor("editor-light", dark: false) { $0.chooseTool(.rectangle) }
        try editor("editor-selected") { $0.document.append(arrow); $0.chooseTool(.select); $0.selectAnnotation(0) }
        try editor("editor-text") { $0.chooseTool(.text) }
        try editor("editor-crop") { $0.chooseTool(.crop) }
        try editor("editor-narrow", width: 600, height: 420) { $0.chooseTool(.arrow) }
        try editor("editor-color") { $0.pickingImageColor = true; $0.pickedImagePixel = try? CaptureImagePixelReader.read($0.document.image, x: 130, y: 150) }
        try editor("editor-locked") { $0.locked = true }
        func panel(_ name: String, _ content: some View) throws {
            let host = NSHostingView(rootView: content)
            host.appearance = NSAppearance(named: .darkAqua); host.frame = CGRect(origin: .zero, size: host.fittingSize)
            try write(host, name, dir)
        }
        let model = CaptureEditorModel(image: try picture()); model.showPinLibrary = {}
        try panel("pin-options", CapturePinOptions(model: model))
        try panel("adjust", CaptureImageAdjustmentControls(model: model).padding(8).fixedSize())
        try editor("editor-text-found") { $0.recognition = "Thermo\nhttps://example.com" }
    }
}
