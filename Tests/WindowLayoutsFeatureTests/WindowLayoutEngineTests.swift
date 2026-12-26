import CoreGraphics
import XCTest
@testable import WindowLayoutsFeature

/// Behaves like a window behind Accessibility: a size is limited to what fits on the display the
/// window is on now, and by the app's own limits.
final class FakeWindow: ArrangeableWindow, @unchecked Sendable {
    let identity: AnyHashable
    var rect: CGRect
    var minimum = CGSize.zero
    var canResize = true
    var movable = true
    var problem: WindowRefusal?
    var displays: [CGRect] = []
    var writes = 0
    /// Ignores this many size changes first, as an app does while it adopts a new display.
    var ignoredSizes = 0
    init(_ rect: CGRect, id: String = "window") { self.rect = rect; identity = id }
    func check() throws { if let problem { throw problem } }
    func frame() -> CGRect? { rect }
    func setPosition(_ value: CGPoint) { writes += 1; if movable { rect.origin = value } }
    func setSize(_ value: CGSize) {
        writes += 1
        guard canResize else { return }
        if ignoredSizes > 0 { ignoredSizes -= 1; return }
        var size = CGSize(width: max(value.width, minimum.width), height: max(value.height, minimum.height))
        if let display = displays.first(where: { $0.contains(rect.origin) }) {
            size.width = min(size.width, display.width); size.height = min(size.height, display.height)
        }
        rect.size = size
    }
    func adjusting(_ changes: () -> Void) { changes() }
}

final class WindowLayoutEngineTests: XCTestCase {
    private let main = DisplayArea(id: 1, frame: .init(x: 0, y: 0, width: 1440, height: 900), visible: .init(x: 0, y: 25, width: 1440, height: 805))
    private let side = DisplayArea(id: 2, frame: .init(x: 1440, y: 0, width: 2560, height: 1440), visible: .init(x: 1440, y: 25, width: 2560, height: 1415))
    private let start = CGRect(x: 100, y: 100, width: 600, height: 400)
    private let target = WindowTarget(pid: 1)
    private func engine(_ window: FakeWindow) -> WindowLayoutEngine { .init(lookup: { _ in window }, pause: {}) }

    func testCycleSurvivesAMinimumSizeAndRestoreReturnsToTheFirstFrame() async {
        let window = FakeWindow(start); window.minimum = .init(width: 600, height: 300)
        let engine = engine(window), displays = DisplayArrangement([main])
        var frames: [CGRect] = []
        for _ in 0..<4 { _ = await engine.arrange(.rightHalf, target: target, displays: displays); frames.append(window.rect) }
        XCTAssertEqual(frames.map(\.width), [720, 960, 600, 720])
        XCTAssertTrue(frames.allSatisfy { $0.maxX == 1440 }, "a window that refuses a third still ends at the edge")
        _ = await engine.arrange(.maximize, target: target, displays: displays)
        let restored = await engine.arrange(.restore, target: target, displays: displays)
        XCTAssertEqual(restored, .placed(start)); XCTAssertEqual(window.rect, start)
        let again = await engine.arrange(.restore, target: target, displays: displays)
        XCTAssertEqual(again, .refused(.nothingToRestore)); XCTAssertEqual(window.rect, start)
    }
    func testAMoveByThePersonStartsANewCycleAndANewRestoreFrame() async {
        let window = FakeWindow(start), engine = engine(window), displays = DisplayArrangement([main])
        _ = await engine.arrange(.leftHalf, target: target, displays: displays)
        let moved = CGRect(x: 300, y: 200, width: 720, height: 500); window.rect = moved
        _ = await engine.arrange(.leftHalf, target: target, displays: displays)
        XCTAssertEqual(window.rect.width, 720); XCTAssertEqual(window.rect.minX, 0)
        _ = await engine.arrange(.restore, target: target, displays: displays)
        XCTAssertEqual(window.rect, moved)
    }
    func testCrossingToALargerDisplayGetsTheSizeTheOldDisplayRefused() async {
        let window = FakeWindow(start); window.displays = [main.frame, side.frame]
        let engine = engine(window), displays = DisplayArrangement([main, side])
        _ = await engine.arrange(.maximize, target: target, displays: displays)
        let first = await engine.arrange(.nextDisplay, target: target, displays: displays)
        XCTAssertEqual(first, .placed(side.visible))
        _ = await engine.arrange(.nextDisplay, target: target, displays: displays)
        XCTAssertEqual(window.rect, main.visible)
        window.ignoredSizes = 2
        let late = await engine.arrange(.nextDisplay, target: target, displays: displays)
        XCTAssertEqual(late, .placed(side.visible))
    }
    func testAFixedSizeWindowIsMovedWithoutBeingResized() async {
        let window = FakeWindow(start); window.canResize = false
        let outcome = await engine(window).arrange(.bottomRight, target: target, displays: .init([main]))
        XCTAssertEqual(outcome, .otherSize(.init(x: 840, y: 430, width: 600, height: 400)))
    }
    func testRefusalsLeaveTheWindowAloneAndSayWhy() async {
        for reason in [WindowRefusal.fullScreen, .unsupported, .notResponding] {
            let window = FakeWindow(start); window.problem = reason
            let outcome = await engine(window).arrange(.leftHalf, target: target, displays: .init([main]))
            XCTAssertEqual(outcome, .refused(reason)); XCTAssertEqual(window.writes, 0)
        }
        let window = FakeWindow(start), one = engine(window)
        let single = await one.arrange(.nextDisplay, target: target, displays: .init([main]))
        XCTAssertEqual(single, .refused(.oneDisplay))
        let none = await one.arrange(.leftHalf, target: target, displays: .init([]))
        XCTAssertEqual(none, .refused(.unsupported)); XCTAssertEqual(window.writes, 0)
        let stuck = FakeWindow(start); stuck.canResize = false; stuck.movable = false
        let unmoved = await engine(stuck).arrange(.leftHalf, target: target, displays: .init([main]))
        XCTAssertEqual(unmoved, .refused(.unmoved))
        let missing = WindowLayoutEngine(lookup: { _ in throw WindowRefusal.noWindow }, pause: {})
        let lost = await missing.arrange(.leftHalf, target: target, displays: .init([main]))
        XCTAssertEqual(lost, .refused(.noWindow))
    }
    func testAWindowAlreadyInPlaceIsNotTouched() async {
        let window = FakeWindow(main.visible)
        let outcome = await engine(window).arrange(.maximize, target: target, displays: .init([main]))
        XCTAssertEqual(outcome, .placed(main.visible)); XCTAssertEqual(window.writes, 0)
    }
    func testStoppingForgetsSavedFramesAndHistoryIsBounded() async {
        let window = FakeWindow(start), engine = engine(window)
        _ = await engine.arrange(.leftHalf, target: target, displays: .init([main])); await engine.finish()
        let outcome = await engine.arrange(.restore, target: target, displays: .init([main]))
        XCTAssertEqual(outcome, .refused(.nothingToRestore))
        var history = WindowHistory(limit: 3)
        for n in 0..<10 { history.record(.init(layout: .maximize, step: 0, frame: main.visible, display: 1), for: n, before: start) }
        XCTAssertEqual(history.count, 3); XCTAssertNil(history.original(6)); XCTAssertEqual(history.original(9), start)
    }
}
