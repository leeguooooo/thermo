import AVFoundation
import XCTest
@testable import CaptureCore

final class CaptureAutoZoomTests:XCTestCase {
    let fixtures=CaptureArchiveFixtures(),size=CGSize(width:1000,height:500),full=CGRect(x:0,y:0,width:1000,height:500)
    func pointer(_ time:Double,_ x:Double?,_ y:Double?,down:Bool = true) -> CaptureArchivedPointer { .init(time:time,sample:.init(x:x,y:y,buttons:down ? 1 : 0)) }
    func zoom(_ pointers:[CaptureArchivedPointer],crop:CGRect? = nil,level:Double = 2) -> CaptureAutoZoom { .init(pointers:pointers,size:size,crop:crop ?? full,level:level) }

    func testMovesInBeforeAClickAndBackOutAfterwards() {
        let zoom=zoom([pointer(5,0.5,0.5),pointer(5.1,0.5,0.5,down:false)])
        XCTAssertEqual(zoom.view(at:4.3,crop:full),full);XCTAssertEqual(zoom.view(at:8,crop:full),full)
        let moving=zoom.view(at:4.7,crop:full)
        XCTAssertTrue(moving.width < 1000 && moving.width > 500)
        for time in [5,6,6.8] { XCTAssertEqual(zoom.view(at:time,crop:full),CGRect(x:250,y:125,width:500,height:250),"\(time)") }
    }
    func testStaysInsideTheCropAndKeepsItsShape() {
        let crop=CGRect(x:100,y:100,width:400,height:200)
        let zoom=zoom([pointer(2,0.11,0.21),pointer(3,0.49,0.59),pointer(3.1,0.9,0.9)],crop:crop)
        for step in 0..<80 {
            let view=zoom.view(at:Double(step)/10,crop:crop)
            XCTAssertTrue(crop.insetBy(dx:-0.001,dy:-0.001).contains(view));XCTAssertEqual(view.width/view.height,2,accuracy:0.0001)
        }
        XCTAssertEqual(zoom.view(at:2,crop:crop).origin,CGPoint(x:100,y:100))
        XCTAssertEqual(self.zoom([pointer(2,0.9,0.9),pointer(3,nil,nil)],crop:crop).view(at:2,crop:crop),crop,"clicks outside the crop are not shown")
    }
    func testNearbyClicksAreOneVisitAndTheViewNeverJumps() {
        let zoom=zoom([pointer(2,0.3,0.5),pointer(2.1,0.3,0.5,down:false),pointer(4,0.7,0.5),pointer(4.1,0.7,0.5,down:false),pointer(20,0.3,0.5)])
        XCTAssertEqual(zoom.view(at:3,crop:full).width,500);XCTAssertEqual(zoom.view(at:4,crop:full).midX,700);XCTAssertEqual(zoom.view(at:12,crop:full),full)
        var last=zoom.view(at:0,crop:full)
        for step in 1..<1500 {
            let next=zoom.view(at:Double(step)/60,crop:full)
            XCTAssertLessThan(abs(next.minX-last.minX),30);XCTAssertLessThan(abs(next.width-last.width),30);last=next
        }
    }
    func testDrawsTheClickedPartLargerAndLeavesTheRestAlone() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("thermo-zoom-test-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false);addTeardownBlock { try FileManager.default.removeItem(at:root) }
        func time(_ seconds:Double) -> CMTime { CMTime(seconds:seconds,preferredTimescale:60000) }
        let archive=try CaptureFrameArchive(root:root.appendingPathComponent("frames"),header:.init(width:160,height:120,fps:5))
        // Two halves; the click is well inside one of them.
        XCTAssertTrue(try archive.appendVideo(fixtures.frame(.blue,split:true),at:time(100)))
        archive.recordPointer(.init(x:0.5,y:0.1,buttons:1),at:time(103));archive.recordPointer(.init(x:0.5,y:0.1),at:time(103.1))
        _=try await archive.finish(at:time(110))
        let source=try CaptureFrameArchiveSource.load(archive.root)
        var edits=CaptureNormalEdits();edits.showCursor=false;edits.showClicks=false
        let plain=try CaptureNormalRenderer(source:source,edits:edits);edits.clickZoom=2
        let zoomed=try CaptureNormalRenderer(source:source,edits:edits)
        // Upper and lower quarter differ in the whole picture and are the same colour once moved in.
        let far=try (fixtures.color(plain.image(at:3),x:80,y:20),fixtures.color(plain.image(at:3),x:80,y:100))
        XCTAssertGreaterThan(abs(far.0.redComponent-far.1.redComponent),0.7)
        let near=try (fixtures.color(zoomed.image(at:3),x:80,y:20),fixtures.color(zoomed.image(at:3),x:80,y:100))
        XCTAssertLessThan(abs(near.0.redComponent-near.1.redComponent),0.1);XCTAssertGreaterThan(near.0.blueComponent,0.7)
        XCTAssertEqual(try CaptureDocument(image:zoomed.image(at:8)).data(),try CaptureDocument(image:plain.image(at:8)).data())
        try edits.save(to:archive.root);XCTAssertEqual(try CaptureNormalEdits.load(from:archive.root).clickZoom,2)
        edits.clickZoom=9;XCTAssertFalse(edits.valid)
    }
}
