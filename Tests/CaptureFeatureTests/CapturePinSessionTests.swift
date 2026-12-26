import AppKit
import CaptureCore
import XCTest
@testable import CaptureFeature

final class CapturePinSessionTests:XCTestCase {
    @MainActor private func image() throws -> CGImage {
        _=NSApplication.shared
        let ctx=try XCTUnwrap(CGContext(data:nil,width:80,height:60,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue));return try XCTUnwrap(ctx.makeImage())
    }
    @MainActor func testFeatureSuspensionPreservesOpenPinsAndEditsForReenable() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let session=CapturePinSession(store:.init(root:root)),id=try session.open(image())
        let editor=try XCTUnwrap(session.windows[id])
        editor.model.pinTitle="Kept through module switch"
        try session.flushForQuit()
        session.suspendWindows()
        XCTAssertTrue(session.windows.isEmpty)
        XCTAssertEqual(session.count,1)
        XCTAssertNil(session.library.pins.first { $0.id == id }?.closedAt)
        let saved=try session.store.load(defaultName:"Default")
        XCTAssertEqual(saved.pins.first { $0.id == id }?.title,"Kept through module switch")
        XCTAssertNil(saved.pins.first { $0.id == id }?.closedAt)
        session.restoreWindows()
        XCTAssertEqual(session.windows[id]?.model.pinTitle,"Kept through module switch")
        session.closeAll()
    }
    @MainActor func testSwitchMoveCloseAndRestoreKeepGroupsIndependent() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString);defer { try? FileManager.default.removeItem(at:root) }
        let session=CapturePinSession(store:.init(root:root)),firstGroup=session.library.currentGroupID
        let first=try session.open(image());let other=try session.createGroup(name:"Other")
        XCTAssertEqual(session.count,0);XCTAssertFalse(session.windows[first]?.window?.isVisible ?? true)
        let second=try session.open(image());session.windows[second]?.model.pinTitle="Second"
        session.closeAll();XCTAssertNotNil(session.library.pins.first { $0.id == second }?.closedAt);XCTAssertEqual(session.count,0)
        try session.switchGroup(firstGroup);try session.restore();XCTAssertEqual(session.count,1)
        XCTAssertNotNil(session.library.pins.first { $0.id == second }?.closedAt)
        try session.movePin(first,to:other);XCTAssertEqual(session.count,0)
        try session.switchGroup(other);try session.restore(second);XCTAssertEqual(session.count,2)
        try session.setAllHidden(true);XCTAssertFalse(session.windows[first]?.window?.isVisible ?? true)
        try session.setAllHidden(false);XCTAssertTrue(session.windows[first]?.window?.isVisible ?? false)
        session.closeAll()
    }
    @MainActor func testReopenRestoresEditableDocumentAndLastWindowSettings() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString);defer { try? FileManager.default.removeItem(at:root) }
        let session=CapturePinSession(store:.init(root:root));let id=try session.open(image());let model=try XCTUnwrap(session.windows[id]?.model)
        model.document.append(.init(tool:.rectangle,points:[.zero,CGPoint(x:20,y:20)]));model.opacity=0.6;model.zoom=1.5;model.pan=CGPoint(x:12,y:7);model.pinTitle="Restored";try session.flush()
        let reopened=CapturePinSession(store:.init(root:root));reopened.restoreWindows();let restored=try XCTUnwrap(reopened.windows[id]?.model)
        XCTAssertEqual(restored.document.annotations.count,1);XCTAssertEqual(restored.pinTitle,"Restored");XCTAssertEqual(restored.pan,model.pan);XCTAssertEqual(restored.opacity,0.6)
        // Independent instances cannot overwrite each other after the first commits.
        try reopened.flush();XCTAssertThrowsError(try session.flush())
        for editor in session.windows.values { editor.close() };reopened.closeAll()
    }
    @MainActor func testQuitIsNotBlockedByAnotherProcessOrABrokenLibrary() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString);defer { try? FileManager.default.removeItem(at:root) }
        let stale=CapturePinSession(store:.init(root:root));let writer=CapturePinSession(store:.init(root:root))
        _=try writer.createGroup(name:"Other")
        XCTAssertNoThrow(try stale.flushForQuit());XCTAssertEqual(stale.library.groups.count,2)
        let open=CapturePinSession(store:.init(root:root));let id=try open.open(image());let other=CapturePinSession(store:.init(root:root))
        _=try other.createGroup(name:"Third");XCTAssertNoThrow(try open.flushForQuit());XCTAssertNotNil(open.issue)
        open.windows[id]?.model.document.append(.init(tool:.rectangle,points:[.zero,CGPoint(x:20,y:20)]))
        XCTAssertThrowsError(try open.flushForQuit(),"unsaved pin edits must still stop the quit")
        for editor in open.windows.values { editor.close() }
        try Data("broken".utf8).write(to:root.appendingPathComponent("library.json"))
        let broken=CapturePinSession(store:.init(root:root));XCTAssertNotNil(broken.issue);XCTAssertNoThrow(try broken.flushForQuit())
    }
    @MainActor func testSaveFailureRefusesWindowCloseAndRetainsPixels() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString);defer { try? FileManager.default.removeItem(at:root) }
        let session=CapturePinSession(store:.init(root:root));let id=try session.open(image());let window=try XCTUnwrap(session.windows[id]?.window)
        try Data("broken".utf8).write(to:root.appendingPathComponent("library.json"))
        XCTAssertFalse(session.windows[id]!.windowShouldClose(window));XCTAssertNil(session.library.pins[0].closedAt);XCTAssertNotNil(session.issue)
        session.windows[id]?.close()
    }
    @MainActor func testGroupRenameReorderDeleteAndHistoryLimit() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString);defer { try? FileManager.default.removeItem(at:root) }
        let session=CapturePinSession(store:.init(root:root)),original=session.library.currentGroupID
        let pin=try session.open(image());let group=try session.createGroup(name:"Group",color:"#FF8800")
        XCTAssertThrowsError(try session.createGroup(name:"group"));try session.updateGroup(group,name:"Renamed",color:nil);try session.reorderGroup(group,offset:-1);XCTAssertEqual(session.library.groups.first?.id,group)
        try session.removeGroup(original,movingTo:group);XCTAssertEqual(session.library.pins[0].groupID,group)
        try session.setHistoryLimit(0);session.closeAll();XCTAssertTrue(session.library.pins.isEmpty);XCTAssertNil(session.windows[pin])
        let second=try session.open(image());try session.clearGroup(group);XCTAssertNil(session.windows[second]);XCTAssertTrue(session.library.pins.isEmpty)
    }
    @MainActor func testMovingDormantGroupLoadsItsWindowsAndReloadUsesSavedRevision() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString);defer { try? FileManager.default.removeItem(at:root) }
        let original=CapturePinSession(store:.init(root:root)),first=original.library.currentGroupID
        let other=try original.createGroup(name:"Other"),pin=try original.open(image())
        try original.switchGroup(first)
        for editor in Array(original.windows.values) { editor.close() }
        let fresh=CapturePinSession(store:.init(root:root));fresh.restoreWindows();XCTAssertNil(fresh.windows[pin])
        try fresh.removeGroup(other,movingTo:first);XCTAssertNotNil(fresh.windows[pin]);XCTAssertEqual(fresh.count,1)
        original.retryLoad();XCTAssertEqual(original.library.groups.count,1);XCTAssertNotNil(original.windows[pin]);try original.flush()
        for editor in Array(fresh.windows.values) { editor.close() };original.closeAll()
    }
    @MainActor func testAnnotationEditsReuseTheSavedImageFileAndCropsReplaceIt() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString);defer { try? FileManager.default.removeItem(at:root) }
        let session=CapturePinSession(store:.init(root:root)),id=try session.open(image(),scale:2),model=try XCTUnwrap(session.windows[id]?.model)
        func file() throws -> URL { root.appendingPathComponent("snapshots/"+(try XCTUnwrap(session.library.pins.first { $0.id == id })).snapshotID.uuidString+"/image.png") }
        let first=try file(),marked=try XCTUnwrap(NSBitmapImageRep(cgImage:model.document.image).representation(using:.png,properties:[.interlaced:true]));try marked.write(to:first)
        model.document.append(.init(tool:.rectangle,points:[.zero,CGPoint(x:20,y:20)]));try session.flush()
        XCTAssertNotEqual(try file(),first);XCTAssertEqual(try Data(contentsOf:file()),marked)
        try model.document.crop(to:CGRect(x:0,y:0,width:30,height:20));try session.flush()
        let saved=try session.store.document(for:XCTUnwrap(session.library.pins.first { $0.id == id }))
        XCTAssertEqual(saved.image.width,30);XCTAssertEqual(saved.captureScale,2)
        // Undo brings back an image that is no longer the saved one.
        model.document.undo();try session.flush()
        XCTAssertEqual(try session.store.document(for:XCTUnwrap(session.library.pins.first { $0.id == id })).image.width,80)
        session.closeAll()
    }
    @MainActor func testAutomaticSaveCommitsAnImageChangedWhileOpen() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString);defer { try? FileManager.default.removeItem(at:root) }
        let session=CapturePinSession(store:.init(root:root)),id=try session.open(image()),model=try XCTUnwrap(session.windows[id]?.model)
        let before=session.library.pins[0].snapshotID
        try model.document.crop(to:CGRect(x:0,y:0,width:30,height:20))
        for _ in 0..<400 where session.library.pins[0].snapshotID == before { try await Task.sleep(nanoseconds:10_000_000) }
        XCTAssertNotEqual(session.library.pins[0].snapshotID,before);XCTAssertNil(session.issue)
        XCTAssertEqual(try session.store.document(for:session.library.pins[0]).image.width,30)
        session.closeAll()
    }
}
