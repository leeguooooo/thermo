import CoreGraphics
import XCTest
@testable import WindowLayoutsFeature

final class WindowGeometryTests: XCTestCase {
    // A 1440×900 primary display with a 25-point menu bar and a 70-point Dock at the bottom.
    private let main = DisplayArea(id: 1, frame: .init(x: 0, y: 0, width: 1440, height: 900), visible: .init(x: 0, y: 25, width: 1440, height: 805))
    private let side = DisplayArea(id: 2, frame: .init(x: 1440, y: -180, width: 1920, height: 1080), visible: .init(x: 1440, y: -155, width: 1920, height: 1055))
    private func frame(_ layout: WindowLayout, _ step: Int = 0, _ area: CGRect? = nil) -> CGRect { WindowGeometry.frame(layout, step: step, in: area ?? main.visible)! }

    func testAppKitFramesFlipAroundThePrimaryDisplay() {
        // AppKit: visible frame sits above the Dock; Accessibility: below the menu bar.
        let area = DisplayArea(id: 1, appKitFrame: .init(x: 0, y: 0, width: 1440, height: 900), appKitVisible: .init(x: 0, y: 70, width: 1440, height: 805), primaryHeight: 900)
        XCTAssertEqual(area, main)
        // A display above and one below the primary one.
        XCTAssertEqual(WindowGeometry.flipped(.init(x: 0, y: 900, width: 1440, height: 900), primaryHeight: 900).minY, -900)
        XCTAssertEqual(WindowGeometry.flipped(.init(x: 0, y: -600, width: 800, height: 600), primaryHeight: 900).minY, 900)
        let rect = CGRect(x: 13, y: -47, width: 311, height: 97)
        XCTAssertEqual(WindowGeometry.flipped(WindowGeometry.flipped(rect, primaryHeight: 900), primaryHeight: 900), rect)
    }
    func testHalvesQuartersAndThirdsStayBetweenMenuBarAndDock() {
        XCTAssertEqual(frame(.leftHalf), .init(x: 0, y: 25, width: 720, height: 805))
        XCTAssertEqual(frame(.rightHalf), .init(x: 720, y: 25, width: 720, height: 805))
        XCTAssertEqual(frame(.topHalf).minY, 25)
        XCTAssertEqual(frame(.bottomHalf).maxY, 830)
        XCTAssertEqual(frame(.topRight).origin, .init(x: 720, y: 25))
        XCTAssertEqual(frame(.bottomLeft).maxY, 830)
        XCTAssertEqual(frame(.centerThird), .init(x: 480, y: 25, width: 480, height: 805))
        XCTAssertEqual(frame(.maximize), main.visible)
        XCTAssertEqual(frame(.almostMaximize).size, .init(width: 1296, height: 725))
        for layout in WindowLayout.allCases where layout.fitsDisplay {
            for area in [main.visible, side.visible] { XCTAssertTrue(area.contains(frame(layout, 0, area)), layout.rawValue) }
        }
    }
    func testNeighboursShareAnEdgeOnOddSizes() {
        let odd = CGRect(x: 7, y: 25, width: 1511, height: 943)
        for step in 0..<3 {
            // The matching step on the other side: 1/2 with 1/2, 2/3 with 1/3.
            let other = [0, 2, 1][step]
            XCTAssertEqual(frame(.leftHalf, step, odd).maxX, frame(.rightHalf, other, odd).minX)
            XCTAssertEqual(frame(.topHalf, step, odd).maxY, frame(.bottomHalf, other, odd).minY)
        }
        XCTAssertEqual(frame(.topLeft, 0, odd).maxY, frame(.bottomLeft, 0, odd).minY)
        XCTAssertEqual(frame(.leftThird, 0, odd).maxX, frame(.centerThird, 0, odd).minX)
        XCTAssertEqual(frame(.centerThird, 0, odd).maxX, frame(.rightThird, 0, odd).minX)
        XCTAssertEqual(frame(.leftTwoThirds, 0, odd).maxX, frame(.rightThird, 0, odd).minX)
        XCTAssertEqual(frame(.leftThird, 0, odd).maxX, frame(.rightTwoThirds, 0, odd).minX)
        XCTAssertEqual(frame(.rightThird, 0, odd).maxX, odd.maxX)
    }
    func testRepeatingAHalfCyclesAndAnythingElseStartsOver() throws {
        let displays = DisplayArrangement([main]); var window = CGRect(x: 100, y: 100, width: 600, height: 400), last: WindowPlacement?
        var widths: [CGFloat] = []
        for _ in 0..<4 {
            let plan = try XCTUnwrap(WindowGeometry.plan(.rightHalf, window: window, displays: displays, last: last))
            XCTAssertEqual(plan.frame.maxX, 1440)
            widths.append(plan.frame.width); window = plan.frame
            last = .init(layout: plan.layout, step: plan.step, frame: plan.frame, display: plan.display.id)
        }
        XCTAssertEqual(widths, [720, 960, 480, 720])
        XCTAssertEqual(WindowGeometry.plan(.leftHalf, window: window, displays: displays, last: last)?.step, 0)
        XCTAssertEqual(WindowGeometry.plan(.rightHalf, window: window, displays: displays, last: nil)?.step, 0)
        last?.layout = .topLeft
        XCTAssertEqual(WindowGeometry.plan(.topLeft, window: window, displays: displays, last: last)?.step, 0)
    }
    func testCentringKeepsTheSizeUnlessTheWindowIsTooLarge() {
        XCTAssertEqual(WindowGeometry.centered(.init(width: 640, height: 405), in: main.visible), .init(x: 400, y: 225, width: 640, height: 405))
        XCTAssertEqual(WindowGeometry.centered(.init(width: 2000, height: 405), in: main.visible), .init(x: 0, y: 225, width: 1440, height: 405))
    }

    // MARK: Displays

    func testDisplayOrderIsByRowsAndDoesNotDependOnTheListedOrder() {
        func display(_ id: UInt32, _ x: CGFloat, _ y: CGFloat) -> DisplayArea { let f = CGRect(x: x, y: y, width: 1000, height: 800); return .init(id: id, frame: f, visible: f) }
        // Two rows, and a staircase where neighbours overlap vertically but the ends do not.
        let grid = [display(1, 0, 0), display(2, 1000, 40), display(3, 0, 900), display(4, 1000, 900)]
        let stairs = [display(1, 2000, 0), display(2, 1000, 500), display(3, 0, 1000)]
        for (list, expected) in [(grid, [1, 2, 3, 4]), (stairs, [3, 2, 1])] as [([DisplayArea], [UInt32])] {
            XCTAssertEqual(DisplayArrangement(list).displays.map(\.id), expected)
            XCTAssertEqual(DisplayArrangement(list.reversed()).displays.map(\.id), expected)
        }
        let ordered = DisplayArrangement(grid)
        XCTAssertEqual(ordered.neighbor(of: grid[3], forward: true)?.id, 1)
        XCTAssertEqual(ordered.neighbor(of: grid[0], forward: false)?.id, 4)
        XCTAssertNil(DisplayArrangement([main]).neighbor(of: main, forward: true))
    }
    func testAWindowBelongsToTheDisplayWithItsTitleBarOrTheNearestOne() {
        let displays = DisplayArrangement([main, side])
        XCTAssertEqual(displays.display(for: .init(x: 1300, y: 100, width: 800, height: 400))?.id, 2)
        XCTAssertEqual(displays.display(for: .init(x: 900, y: 100, width: 800, height: 400))?.id, 1)
        let below = DisplayArea(id: 3, frame: .init(x: 0, y: 900, width: 1440, height: 900), visible: .init(x: 0, y: 925, width: 1440, height: 875))
        XCTAssertEqual(DisplayArrangement([main, below]).display(for: .init(x: 100, y: 850, width: 500, height: 700))?.id, 1)
        XCTAssertEqual(displays.display(for: .init(x: 9000, y: 100, width: 800, height: 400))?.id, 2)
        XCTAssertNil(DisplayArrangement([]).display(for: .init(x: 0, y: 0, width: 10, height: 10)))
    }
    func testMovingToAnotherDisplayKeepsALayoutOrTheRelativePlace() throws {
        let displays = DisplayArrangement([main, side])
        let wide = frame(.leftHalf, 1)
        let kept = try XCTUnwrap(WindowGeometry.plan(.nextDisplay, window: wide, displays: displays, last: .init(layout: .leftHalf, step: 1, frame: wide, display: 1)))
        XCTAssertEqual(kept.frame, frame(.leftHalf, 1, side.visible)); XCTAssertEqual(kept.layout, .leftHalf); XCTAssertEqual(kept.step, 1)
        let free = try XCTUnwrap(WindowGeometry.plan(.previousDisplay, window: .init(x: 520, y: 227.5, width: 400, height: 400), displays: displays, last: nil))
        XCTAssertEqual(free.display.id, 2); XCTAssertEqual(free.frame.size, .init(width: 400, height: 400))
        XCTAssertEqual(free.frame.midX, side.visible.midX, accuracy: 1); XCTAssertEqual(free.frame.midY, side.visible.midY, accuracy: 1)
        XCTAssertNil(WindowGeometry.plan(.nextDisplay, window: wide, displays: .init([main]), last: nil))
    }
    func testTransferKeepsEdgesAndNeverOverflowsASmallerDisplay() {
        XCTAssertEqual(WindowGeometry.transferred(main.visible, from: main.visible, to: side.visible), side.visible)
        let corner = CGRect(x: 1040, y: 530, width: 400, height: 300)
        let moved = WindowGeometry.transferred(corner, from: main.visible, to: side.visible)
        XCTAssertEqual(moved.maxX, side.visible.maxX); XCTAssertEqual(moved.maxY, side.visible.maxY); XCTAssertEqual(moved.size, corner.size)
        let large = CGRect(x: 1500, y: -100, width: 1700, height: 950)
        XCTAssertTrue(main.visible.contains(WindowGeometry.transferred(large, from: side.visible, to: main.visible)))
    }

    // MARK: Windows with their own size

    func testARefusedSizeStaysAgainstTheTargetsEdgesAndOnTheDisplay() {
        let area = main.visible
        // A minimum width wider than half: flush right, not off the display.
        XCTAssertEqual(WindowGeometry.settledOrigin(target: frame(.rightHalf), actual: .init(width: 900, height: 805), in: area), .init(x: 540, y: 25))
        XCTAssertEqual(WindowGeometry.settledOrigin(target: frame(.leftHalf), actual: .init(width: 900, height: 805), in: area), .init(x: 0, y: 25))
        // A terminal's character grid: a few points short.
        XCTAssertEqual(WindowGeometry.settledOrigin(target: frame(.bottomRight), actual: .init(width: 713, height: 395), in: area), .init(x: 727, y: 435))
        XCTAssertEqual(WindowGeometry.settledOrigin(target: area, actual: .init(width: 1433, height: 798), in: area), area.origin)
        // A fixed-size window goes to the middle of the space it was given.
        XCTAssertEqual(WindowGeometry.settledOrigin(target: area, actual: .init(width: 440, height: 205), in: area), .init(x: 500, y: 325))
        XCTAssertEqual(WindowGeometry.settledOrigin(target: frame(.centerThird), actual: .init(width: 600, height: 805), in: area).x, 420)
        // Larger than the display: the title bar stays reachable.
        XCTAssertEqual(WindowGeometry.settledOrigin(target: frame(.bottomRight), actual: .init(width: 1600, height: 1000), in: area), area.origin)
    }
    func testASavedFrameIsBroughtBackOnlyWhenItsDisplayIsGone() {
        let saved = CGRect(x: 2000, y: 0, width: 800, height: 600)
        XCTAssertEqual(WindowGeometry.reachable(saved, displays: .init([main, side])), saved)
        XCTAssertEqual(WindowGeometry.reachable(saved, displays: .init([main])), .init(x: 640, y: 25, width: 800, height: 600))
        let partlyOff = CGRect(x: -300, y: 200, width: 800, height: 600)
        XCTAssertEqual(WindowGeometry.reachable(partlyOff, displays: .init([main])), partlyOff)
    }
    func testEveryLayoutIsListedOnce() {
        XCTAssertEqual(WindowLayoutGroup.allCases.flatMap(\.layouts).map(\.rawValue).sorted(), WindowLayout.allCases.map(\.rawValue).sorted())
    }
}
