import AppKit
import SwiftUI
import XCTest
@testable import ThermoUI

@MainActor final class PageColumnTests: XCTestCase {
    private final class Box { var frame = CGRect.zero }

    private func column(in width: CGFloat) -> CGRect {
        let box = Box()
        let view = Color.clear.frame(maxWidth: .infinity).frame(height: 10)
            .background(GeometryReader { g in Color.clear.onAppear { box.frame = g.frame(in: .global) } })
            .pageColumn()
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: .init(x: -6000, y: -6000, width: width, height: 40), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        window.orderOut(nil)
        return box.frame
    }

    /// Padding goes outside the width limit: content is the full 960, centered, not 896 on the left.
    func testTheColumnIsFullWidthAndCenteredInAWideWindow() {
        let frame = column(in: 1400)
        XCTAssertEqual(frame.width, Theme.pageWidth, accuracy: 1)
        XCTAssertEqual(frame.minX, (1400 - Theme.pageWidth) / 2, accuracy: 1)
    }

    func testTheColumnKeepsItsMarginsInANarrowWindow() {
        let frame = column(in: 800)
        XCTAssertEqual(frame.width, 800 - 2 * Theme.pagePadding, accuracy: 1)
        XCTAssertEqual(frame.minX, Theme.pagePadding, accuracy: 1)
    }
}
