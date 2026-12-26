import AppKit
import XCTest
@testable import CaptureFeature

final class CaptureAnnotationInspectorTests:XCTestCase {
    @MainActor func testUndoAndRedoKeepInspectorInSyncWithSelectedObject() throws {
        _=NSApplication.shared
        let ctx=try XCTUnwrap(CGContext(data:nil,width:64,height:64,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
        let model=CaptureEditorModel(image:try XCTUnwrap(ctx.makeImage()))
        model.document.append(.init(tool:.mosaic,points:[CGPoint(x:10,y:10),CGPoint(x:40,y:40)]))
        model.selectAnnotation(0);model.annotationOptions.strength=36;model.applySelectedStyle()
        XCTAssertEqual(model.document.annotations[0].options.strength,36)
        model.undoAnnotation();XCTAssertEqual(model.document.annotations[0].options.strength,12);XCTAssertEqual(model.annotationOptions.strength,12)
        model.redoAnnotation();XCTAssertEqual(model.annotationOptions.strength,36)
    }
    @MainActor func testRemovingObjectClearsInvalidSelection() throws {
        _=NSApplication.shared
        let ctx=try XCTUnwrap(CGContext(data:nil,width:64,height:64,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
        let model=CaptureEditorModel(image:try XCTUnwrap(ctx.makeImage()))
        model.document.append(.init(tool:.rectangle,points:[.zero,CGPoint(x:20,y:20)]));model.selectAnnotation(0)
        model.undoAnnotation();XCTAssertNil(model.selectedAnnotation)
    }
    @MainActor func testObjectSearchLocatesOverlappingMarkWithoutEditingItsNeighboursOrLayerOrder() throws {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 160, height: 120, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let model = CaptureEditorModel(image: try XCTUnwrap(ctx.makeImage()))
        model.document.append(.init(tool: .text, points: [.init(x: 10, y: 20)], text: "Budget draft"))
        model.document.append(.init(tool: .rectangle, points: [.init(x: 5, y: 10), .init(x: 150, y: 80)]))
        model.document.append(.init(tool: .text, points: [.init(x: 15, y: 22)], text: "Budget final"))
        XCTAssertEqual(model.matchingAnnotations(" budget "), [2, 0])
        XCTAssertEqual(model.matchingAnnotations("#1"), [0])
        var requests: [CGRect] = []
        model.revealAnnotation = { requests.append($0) }
        let revision = model.revision
        model.locateAnnotation(at: 0, revision: revision)
        XCTAssertEqual(model.selectedAnnotation, 0)
        XCTAssertEqual(model.revision, revision)
        XCTAssertEqual(requests, [model.document.annotations[0].bounds])
        model.text = "Budget revised"; model.applySelectedStyle()
        XCTAssertEqual(model.document.annotations.map(\.text), ["Budget revised", "", "Budget final"])
        model.undoAnnotation()
        XCTAssertEqual(model.document.annotations.map(\.text), ["Budget draft", "", "Budget final"])
        model.redoAnnotation()
        XCTAssertEqual(model.text, "Budget revised")
        model.locateAnnotation(at: 1, revision: revision)
        XCTAssertEqual(model.selectedAnnotation, 0, "A stale listing must not select a different mark")
        model.locked = true
        model.locateAnnotation(at: 2, revision: model.revision)
        XCTAssertEqual(model.selectedAnnotation, 0)
    }

    @MainActor func testFindingMarkRevealsItAtTheCurrentZoom() throws {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 160, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let model = CaptureEditorModel(image: try XCTUnwrap(ctx.makeImage()))
        let canvas = CaptureCanvas.Canvas(model: model)
        canvas.frame = CGRect(x: 0, y: 0, width: 320, height: 200)
        model.document.append(.init(tool: .rectangle, points: [.init(x: 70, y: 40), .init(x: 90, y: 60)]))
        model.zoom = 2; model.pan = CGPoint(x: 650, y: 550)
        model.locateAnnotation(at: 0, revision: model.revision)
        XCTAssertEqual(model.zoom, 2)
        XCTAssertEqual(model.pan, .zero)
        model.pan = CGPoint(x: 4, y: 3)
        model.locateAnnotation(at: 0, revision: model.revision)
        XCTAssertEqual(model.pan, CGPoint(x: 4, y: 3), "A visible mark must not jump")
    }
    @MainActor func testOneSliderGestureIsOneUndoStepAndKeepsOlderHistory() throws {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let model = CaptureEditorModel(image: try XCTUnwrap(ctx.makeImage()))
        var now: TimeInterval = 0
        model.styleClock = { now }
        model.document.append(.init(tool: .rectangle, points: [.zero, CGPoint(x: 20, y: 20)], width: 4))
        model.document.append(.init(tool: .rectangle, points: [.zero, CGPoint(x: 30, y: 30)], width: 4))
        func drag(to end: Double) {
            for step in 1...150 { now += 0.02; model.lineWidth = 1 + (end - 1) * Double(step) / 150; model.applySelectedStyle() }
        }
        model.selectAnnotation(0); drag(to: 9)
        now += 5; drag(to: 6)                                                        // a second gesture
        now += 0.1; model.annotationOptions.ellipse = true; model.applySelectedStyle()    // a toggle is always its own step
        model.selectAnnotation(1); drag(to: 7)
        model.undoAnnotation(); XCTAssertEqual(model.document.annotations[1].width, 4)
        model.undoAnnotation(); XCTAssertFalse(model.document.annotations[0].options.ellipse); XCTAssertEqual(model.document.annotations[0].width, 6)
        model.undoAnnotation(); XCTAssertEqual(model.document.annotations[0].width, 9)
        model.undoAnnotation(); XCTAssertEqual(model.document.annotations[0].width, 4)
        model.undoAnnotation(); XCTAssertEqual(model.document.annotations.count, 1)
        model.undoAnnotation(); XCTAssertTrue(model.document.annotations.isEmpty); XCTAssertFalse(model.document.canUndo)
    }
}
