import AppKit
import CaptureCore
import NativeFeatureAPI
import XCTest
@testable import CaptureFeature

@available(macOS 14, *)
@MainActor final class CaptureScreenshotSelectorTests: XCTestCase {
    private enum Failure: Error, Equatable { case item(Int) }

    func testDisplaysAreCapturedTogetherInOrder() async throws {
        var started = 0, waiting: [CheckedContinuation<Void, Never>] = []
        let values = try await CaptureScreenshotSelector.concurrently([1, 2, 3]) { item in
            started += 1
            // Nobody finishes until everybody has started; one at a time would hang here.
            if started == 3 { waiting.forEach { $0.resume() } } else { await withCheckedContinuation { waiting.append($0) } }
            return item * 10
        }
        XCTAssertEqual(values, [10, 20, 30])
        do {
            _ = try await CaptureScreenshotSelector.concurrently([1, 2, 3]) { item -> Int in
                if item == 2 { try await Task.sleep(nanoseconds: 20_000_000) }
                if item > 1 { throw Failure.item(item) }
                return item
            }
            XCTFail("Expected a failure")
        } catch { XCTAssertEqual(error as? Failure, .item(2), "the first display's error, not the fastest one") }
    }

    func testAnotherDisplayTakesTheKeyboardOnlyWhenNoSelectionHoldsIt() {
        XCTAssertTrue(CaptureScreenshotSelector.takesKeyboard(entering: 1, holding: [false, false]))
        XCTAssertFalse(CaptureScreenshotSelector.takesKeyboard(entering: 1, holding: [true, false]))
        XCTAssertTrue(CaptureScreenshotSelector.takesKeyboard(entering: 0, holding: [true, false]))
    }

    /// Everything a mouse move changes on screen must lie inside the areas it repaints.
    func testPartialRepaintsCoverEveryChangedPixel() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.screens.first else { throw XCTSkip("No display") }
        let size = CGSize(width: 480, height: 360)
        let image = try XCTUnwrap(CGContext(data: nil, width: 960, height: 720, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue).map { ctx -> CGImage? in
            for x in 0..<60 { for y in 0..<45 { ctx.setFillColor(red: CGFloat(x) / 60, green: CGFloat(y) / 45, blue: 0.5, alpha: 1); ctx.fill(CGRect(x: x * 16, y: y * 16, width: 16, height: 16)) } }
            return ctx.makeImage()
        } ?? nil)
        let frozen = CaptureScreenshotSelector.Frozen(screen: screen, displayID: 0, image: image,
                                                      windows: [CGRect(x: 40, y: 5, width: 120, height: 80), CGRect(x: 200, y: 120, width: 160, height: 150)])
        let view = SelectorView(frame: CGRect(origin: .zero, size: size), frozen: frozen, purpose: .screenshot(confirm: nil), work: FeatureTasks())
        let window = NSWindow(contentRect: CGRect(x: -20000, y: -20000, width: size.width, height: size.height), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = view
        defer { window.close() }
        func event(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: size.height - y), modifierFlags: [], timestamp: 0,
                                             windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        let width = Int(size.width), height = Int(size.height)
        func pixels() throws -> [UInt32] {
            var data = [UInt32](repeating: 0, count: width * height)
            try data.withUnsafeMutableBytes { bytes in
                let ctx = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                ctx.translateBy(x: 0, y: size.height); ctx.scaleBy(x: 1, y: -1)
                NSGraphicsContext.saveGraphicsState(); defer { NSGraphicsContext.restoreGraphicsState() }
                NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
                view.draw(view.bounds)
            }
            return data
        }
        var before = try pixels()
        func check(_ label: String, _ change: () throws -> Void) throws {
            let highlight = view.highlightArea, magnifier = view.magnifierArea
            try change()
            let damage = CaptureSelectionGeometry.damage(highlight: (highlight, view.highlightArea), magnifier: (magnifier, view.magnifierArea))
            let after = try pixels()
            var missed = 0
            for y in 0..<height { for x in 0..<width where before[y * width + x] != after[y * width + x] {
                let pixel = CGRect(x: x, y: y, width: 1, height: 1)
                if !damage.contains(where: { $0.contains(pixel) }) { missed += 1 }
            } }
            XCTAssertEqual(missed, 0, label)
            before = after
        }
        // Between windows, onto the bare display, and into the corner where the magnifier flips.
        for (x, y) in [(60, 30), (70, 40), (250, 200), (400, 20), (470, 350), (100, 60)] as [(CGFloat, CGFloat)] {
            try check("move to \(x),\(y)") { view.mouseMoved(with: try event(.mouseMoved, x, y)) }
        }
        try check("press") { view.mouseDown(with: try event(.leftMouseDown, 100, 60)) }
        for (x, y) in [(180, 160), (300, 300), (220, 180)] as [(CGFloat, CGFloat)] {
            try check("draw to \(x),\(y)") { view.mouseDragged(with: try event(.leftMouseDragged, x, y)) }
        }
        view.mouseUp(with: try event(.leftMouseUp, 220, 180)); before = try pixels()
        XCTAssertTrue(view.holdsKeyboard)
        try check("hover over a finished selection") { view.mouseMoved(with: try event(.mouseMoved, 150, 100)) }
        view.mouseDown(with: try event(.leftMouseDown, 150, 100)); before = try pixels()
        try check("move the selection") { view.mouseDragged(with: try event(.leftMouseDragged, 260, 220)) }
        view.mouseUp(with: try event(.leftMouseUp, 260, 220))
        view.clearSelection(); XCTAssertFalse(view.holdsKeyboard)
    }
}
