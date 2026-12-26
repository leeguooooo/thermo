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
        try editor("editor-backdrop") { $0.document.append(arrow); try? $0.setBackdrop(.init()) }
        try model.setBackdrop(.init(fill: .dusk))
        try panel("backdrop", CaptureBackdropControls(model: model).padding(12).fixedSize())
        func window(_ name: String, _ width: CGFloat, _ height: CGFloat, _ content: some View) throws {
            try panel(name, content.frame(width: width, height: height))
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("thermo-shot-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = CapturePinSession(store: .init(root: root))
        _ = try session.createGroup(name: "设计稿", color: "#3A86F7", switchTo: false)
        for title in ["登录页", "", "报错截图"] {
            let id = try session.open(try picture())
            session.windows[id]?.model.pinTitle = title
        }
        if let last = session.library.pins.last { session.windows[last.id]?.window?.performClose(nil) }
        try panel("pin-group", CapturePinGroupEditor(name: "设计稿", color: "#3A86F7", isNew: true) { _, _, _ in })
        try panel("pin-export", CapturePinBatchExportView(session: session).padding(16).frame(width: 340))
        try window("pin-library", 800, 560, CapturePinLibraryView(session: session))
        try window("save-settings", 820, 760, CaptureSaveSettingsView(model: CaptureSaveModel(read: { nil }, write: { _ in })))
        session.closeAll()
        let shortcuts = CaptureShortcutModel(backend: CaptureShortcutModelTests.Backend(), read: { nil }, write: { _ in }, pinFocused: { false }, execute: { _ in })
        try window("shortcuts", 940, 620, CaptureActionSettingsView(model: shortcuts))
        let region = CaptureRegionSelector.Region(displayID: 1, rect: CGRect(x: 0, y: 0, width: 640, height: 400), scale: 2)
        let store = CaptureRecordingDraftStore(root: root.appendingPathComponent("drafts"))
        let recording = CaptureRecordingModel(region: region, store: store)
        try window("record-quick", 660, 620, CaptureRecordingView(model: recording, hasRegion: true))
        recording.mode = .normal; recording.recordKeyboard = true
        try window("record-normal", 660, 620, CaptureRecordingView(model: recording, hasRegion: true))
        try panel("record-live", CaptureRecordingLive(phase: .recording, seconds: 83.4, dropped: 0, devicePreview: nil, togglePause: {}, stop: {}).frame(width: 600))
        if #available(macOS 14, *), let screen = NSScreen.screens.first {
            let size = CGSize(width: 900, height: 570)
            let view = SelectorView(frame: CGRect(origin: .zero, size: size), frozen: .init(screen: screen, displayID: 0, image: try picture(), windows: []),
                                    purpose: .screenshot(confirm: nil), work: FeatureTasks())
            let host = NSWindow(contentRect: CGRect(x: -20000, y: -20000, width: size.width, height: size.height), styleMask: [.borderless], backing: .buffered, defer: false)
            host.isReleasedWhenClosed = false; host.appearance = NSAppearance(named: .darkAqua); host.contentView = view
            func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: size.height - y), modifierFlags: [], timestamp: 0,
                                                 windowNumber: host.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            }
            view.mouseDown(with: try mouse(.leftMouseDown, 80, 90)); view.mouseDragged(with: try mouse(.leftMouseDragged, 640, 400)); view.mouseUp(with: try mouse(.leftMouseUp, 640, 400))
            try write(view, "selector", dir)
            host.close()
        }
        try window("record-edit", 624, 260, CaptureNormalSettings(model: recording))
        if #available(macOS 14, *) {
            let scroll = ScrollCaptureModel(region: region)
            try window("scroll-setup", 340, 420, ScrollCaptureView(model: scroll, open: { _ in }))
            scroll.image = try picture(); scroll.frames = 6
            try window("scroll-done", 340, 420, ScrollCaptureView(model: scroll, open: { _ in }))
        }
        try editor("editor-text-found") { $0.recognition = "Thermo\nhttps://example.com" }
    }
}
