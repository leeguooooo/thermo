import CaptureCore
import XCTest
@testable import CaptureFeature

@MainActor final class CaptureRedactionTests: XCTestCase {
    private func model() throws -> CaptureEditorModel {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 400, height: 200, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 200))
        return CaptureEditorModel(image: try XCTUnwrap(ctx.makeImage()))
    }
    private func settle(_ model: CaptureEditorModel) async throws {
        for _ in 0..<200 where model.recognizing { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(model.recognizing)
    }
    func testCoversEveryMatchInOneUndoStepAndLeavesThemSelected() async throws {
        let model = try model()
        model.recognizeImage = { _, _ in
            .init(text: "a@b.io\n13800138000", codes: [], segments: [
                .init(range: NSRange(location: 0, length: 6), bounds: CGRect(x: 0.1, y: 0.6, width: 0.3, height: 0.1)),
                .init(range: NSRange(location: 7, length: 11), bounds: CGRect(x: 0.1, y: 0.2, width: 0.5, height: 0.1))])
        }
        model.redactSensitiveText(); try await settle(model)
        XCTAssertEqual(model.document.annotations.map(\.tool), [.redact, .redact])
        XCTAssertEqual(model.selectedAnnotations, [0, 1]); XCTAssertNil(model.error)
        model.undoAnnotation()
        XCTAssertTrue(model.document.annotations.isEmpty)
    }
    func testSaysSoWhenNothingIsRecognizedAndLeavesALockedPinAlone() async throws {
        let model = try model()
        model.recognizeImage = { _, _ in .init(text: "hello", codes: []) }
        model.redactSensitiveText(); try await settle(model)
        XCTAssertNotNil(model.error); XCTAssertTrue(model.document.annotations.isEmpty)
        model.error = nil; model.locked = true
        model.redactSensitiveText()
        XCTAssertFalse(model.recognizing)
    }
}
