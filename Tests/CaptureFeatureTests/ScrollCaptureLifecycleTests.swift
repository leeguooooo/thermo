import AppKit
import CaptureCore
import ThermoL10n
import XCTest
@testable import CaptureFeature

@available(macOS 14,*)
@MainActor final class ScrollCaptureLifecycleTests:XCTestCase {
    private actor PhysicalRead {
        var continuation:CheckedContinuation<Void,Never>?
        var released=false
        func wait() async{if released{return};await withCheckedContinuation{continuation=$0}}
        func finish(){released=true;continuation?.resume();continuation=nil}
    }
    func testCancelledScrollRemainsBusyUntilActualFrameWorkReturns() async {
        let entered=expectation(description:"controlled physical frame read"),read=PhysicalRead();var calls=0
        let region=CaptureRegionSelector.Region(displayID:0,rect:CGRect(x:0,y:0,width:10,height:10),scale:1)
        let model=ScrollCaptureModel(region:region,captureLoop:{calls+=1;entered.fulfill();await read.wait()})
        model.start();await fulfillment(of:[entered],timeout:2)
        XCTAssertTrue(model.running)
        model.stop()
        XCTAssertTrue(model.running,"feature disable must still see the cancelled physical operation")
        model.start();XCTAssertEqual(calls,1,"old task must retain its slot")
        await read.finish();await model.finishStopping()
        XCTAssertFalse(model.running)
    }
    private func frame(_ width:Int,_ height:Int) throws -> CGImage {
        // One bit per pixel keeps an over-limit frame small.
        let row=(width+7)/8,provider=try XCTUnwrap(CGDataProvider(data:Data(count:row*height) as CFData))
        return try XCTUnwrap(CGImage(width:width,height:height,bitsPerComponent:1,bitsPerPixel:1,bytesPerRow:row,space:CGColorSpaceCreateDeviceGray(),bitmapInfo:[],provider:provider,decode:nil,shouldInterpolate:false,intent:.defaultIntent))
    }
    func testSizeLimitEndsTheRunWithItsMessageAndKeepsTheResultWhileAMismatchGoesOn() async throws {
        let small=try frame(64,64),mismatched=try frame(80,64),huge=try frame(10_000,8_100)
        let region=CaptureRegionSelector.Region(displayID:0,rect:CGRect(x:0,y:0,width:64,height:64),scale:1)
        weak var running:ScrollCaptureModel?
        var continued=false,after=false
        let model=ScrollCaptureModel(region:region,captureLoop:{
            let model=try XCTUnwrap(running)
            var session=try await model.append(small,to:CaptureScrollStitcher()).session
            let step=try await model.append(mismatched,to:session);session=step.session;continued=step.failed
            _=try await model.append(huge,to:session);after=true
        })
        running=model;model.start();await model.finishStopping()
        XCTAssertTrue(continued);XCTAssertFalse(after,"no more frames after the size limit")
        XCTAssertEqual(model.issue,tr(StitchFailure.tooLarge.localizedDescription));XCTAssertTrue(model.image === small);XCTAssertFalse(model.running)
    }
    func testClosedWindowIsReleasedOnlyAfterItsLastFrameFinishes() async throws {
        _=NSApplication.shared
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString);defer{try? FileManager.default.removeItem(at:root)}
        let workspace=CaptureWorkspace(pinSession:.init(store:.init(root:root)),screenCaptureAccess:{XCTFail("no real capture");return false}),read=PhysicalRead()
        defer{workspace.shutdown()}
        let region=CaptureRegionSelector.Region(displayID:0,rect:CGRect(x:0,y:0,width:64,height:64),scale:1),entered=expectation(description:"frame read")
        let window=ScrollCaptureWindow(region:region,captureLoop:{entered.fulfill();await read.wait()},open:{_ in})
        workspace.showScrollCapture(window);window.model.start();await fulfillment(of:[entered],timeout:2)
        window.close();for _ in 0..<20 {await Task.yield()}
        XCTAssertTrue(workspace.scrollWindow === window,"a frame still being read keeps the feature busy")
        await read.finish();await window.finishStopping()
        for _ in 0..<200 where workspace.scrollWindow != nil {try await Task.sleep(nanoseconds:5_000_000)}
        XCTAssertNil(workspace.scrollWindow)
    }
}
