import AppKit
import XCTest
@testable import CaptureCore

final class CaptureBackdropTests:XCTestCase {
    private func document(_ width:Int = 200,_ height:Int = 200,scale:CGFloat = 1) throws -> CaptureDocument {
        let c=try XCTUnwrap(CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
        c.setFillColor(NSColor(deviceRed:1,green:0,blue:0,alpha:1).cgColor);c.fill(CGRect(x:0,y:0,width:width,height:height))
        return CaptureDocument(image:try XCTUnwrap(c.makeImage()),captureScale:scale)
    }
    private func pixel(_ doc:CaptureDocument,_ x:Int,_ y:Int) throws -> NSColor {try XCTUnwrap(NSBitmapImageRep(cgImage:doc.rendered()).colorAt(x:x,y:y)?.usingColorSpace(.deviceRGB))}

    func testSurroundsThePictureAndRoundsItsCorners() throws {
        var doc=try document();try doc.applyBackdrop(.init(fill:.white,margin:.medium,rounded:true,shadow:false))
        XCTAssertEqual(doc.size,CGSize(width:236,height:236))
        XCTAssertGreaterThan(try pixel(doc,4,118).greenComponent,0.98);XCTAssertLessThan(try pixel(doc,118,118).greenComponent,0.02)
        XCTAssertGreaterThan(try pixel(doc,18,18).greenComponent,0.9,"the corner is cut");XCTAssertLessThan(try pixel(doc,18,118).greenComponent,0.02)
        try doc.applyBackdrop(.init(fill:.white,margin:.medium,rounded:false,shadow:false));XCTAssertLessThan(try pixel(doc,18,18).greenComponent,0.02)
        try doc.applyBackdrop(.init(fill:.white,margin:.medium,rounded:false,shadow:true));XCTAssertLessThan(try pixel(doc,118,220).greenComponent,0.95,"shadow below")
    }
    func testMarksStayOnTheirSpotAndChoosingIsOneUndoStep() throws {
        var doc=try document();doc.append(.init(tool:.redact,points:[CGPoint(x:50,y:50),CGPoint(x:100,y:100)]))
        let before=try doc.data()
        for margin in CaptureBackdrop.Margin.allCases {
            try doc.applyBackdrop(.init(fill:.gray,margin:margin));let inset=Int(doc.size.width-200)/2
            XCTAssertEqual(doc.annotations[0].points[0],CGPoint(x:50+inset,y:50+inset));XCTAssertLessThan(try pixel(doc,75+inset,125+inset).redComponent,0.02)
        }
        let framed=try doc.data();doc.undo();XCTAssertEqual(try doc.data(),before);XCTAssertNil(doc.backdrop)
        doc.redo();XCTAssertEqual(try doc.data(),framed);XCTAssertEqual(doc.backdrop?.margin,.large)
        try doc.applyBackdrop(nil);XCTAssertEqual(try doc.data(),before);doc.undo();XCTAssertEqual(try doc.data(),framed)
        doc.append(.init(tool:.redact,points:[.zero,CGPoint(x:20,y:20)]));try doc.applyBackdrop(nil)
        XCTAssertEqual(doc.annotations.count,2);XCTAssertEqual(doc.size,CGSize(width:200,height:200));doc.undo();XCTAssertEqual(doc.backdrop?.margin,.large)
    }
    func testCroppingKeepsTheResultAndStartsAfresh() throws {
        var doc=try document();try doc.applyBackdrop(.init(fill:.dark));try doc.crop(to:CGRect(x:0,y:0,width:100,height:100))
        XCTAssertNil(doc.backdrop);try doc.applyBackdrop(.init(fill:.white));try doc.applyBackdrop(nil);XCTAssertEqual(doc.size,CGSize(width:100,height:100))
        doc.undo();doc.undo();XCTAssertEqual(doc.backdrop?.fill,.dark)
    }
    func testColourAdjustmentsLeaveTheSurroundAlone() throws {
        var doc=try document();try doc.applyBackdrop(.init(fill:.white,shadow:false));try doc.applyImageAdjustments(.init(inverted:true))
        XCTAssertGreaterThan(try pixel(doc,4,118).redComponent,0.98);let inner=try pixel(doc,118,118);XCTAssertLessThan(inner.redComponent,0.02);XCTAssertGreaterThan(inner.greenComponent,0.98)
        let copy=doc.replacingAnnotations([]);XCTAssertEqual(try copy.data(),try doc.data());XCTAssertFalse(copy.canUndo)
    }
    func testASavedPinKeepsItsSurroundChangeable() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("thermo-backdrop-"+UUID().uuidString);defer{try? FileManager.default.removeItem(at:root)}
        let store=CapturePinLibraryStore(root:root);var library=try store.load();let pin=CaptureSavedPin(groupID:library.currentGroupID);library.pins=[pin]
        var doc=try document(scale:2);doc.append(.init(tool:.redact,points:[CGPoint(x:50,y:50),CGPoint(x:100,y:100)]))
        let bare=try doc.data();try doc.applyBackdrop(.init(fill:.dusk,margin:.large));try doc.applyImageAdjustments(.init(grayscale:true))
        try store.save(library,documents:[pin.id:doc])
        let fresh=CapturePinLibraryStore(root:root),loaded=try fresh.load();var restored=try fresh.document(for:loaded.pins[0])
        XCTAssertEqual(restored.backdrop,doc.backdrop);XCTAssertEqual(try restored.data(),try doc.data());XCTAssertFalse(restored.canUndo)
        try restored.applyImageAdjustments(.init());try restored.applyBackdrop(nil);XCTAssertEqual(try restored.data(),bare)
    }
    func testMarginsSuitStripsAndLongCaptures() throws {
        let margin=CaptureBackdrop(margin:.medium)
        XCTAssertEqual(margin.inset(for:CGSize(width:1000,height:40)),18);XCTAssertEqual(margin.inset(for:CGSize(width:1200,height:12000)),342);XCTAssertEqual(margin.inset(for:CGSize(width:10,height:10)),8)
        XCTAssertEqual(try document(scale:2).captureScale,2)
    }
}
