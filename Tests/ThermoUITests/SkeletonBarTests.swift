import AppKit
import SwiftUI
import XCTest
@testable import ThermoUI

@MainActor final class SkeletonBarTests: XCTestCase {
    private func bars(in view: NSView) -> [BreathingBar.Bar] {
        (view as? BreathingBar.Bar).map { [$0] } ?? view.subviews.flatMap(bars)
    }
    private func window(_ view: some View) -> (NSWindow, NSView) {
        let host = NSHostingView(rootView: view), window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 80), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false; window.contentView = host; host.layoutSubtreeIfNeeded(); return (window, host)
    }
    func testABarHasItsSizeAndBreathesInALayer() throws {
        let (window, host) = window(SkeletonBar(width: 120, height: 10).environment(\.windowSamplingActive, true)); defer { window.close() }
        let bar = try XCTUnwrap(bars(in: host).first)
        XCTAssertEqual(bar.bounds.size, CGSize(width: 120, height: 10)); XCTAssertEqual(bar.layer?.cornerRadius, 5)
        XCTAssertEqual(bar.layer?.animation(forKey: BreathingBar.Bar.key) != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }
    func testAHiddenWindowStopsTheBreathing() throws {
        let (window, host) = window(SkeletonBar().environment(\.windowSamplingActive, false)); defer { window.close() }
        let bar = try XCTUnwrap(bars(in: host).first)
        XCTAssertEqual(bar.bounds.width, 300); XCTAssertNil(bar.layer?.animation(forKey: BreathingBar.Bar.key))
        bar.breathing = true; XCTAssertNotNil(bar.layer?.animation(forKey: BreathingBar.Bar.key))
        bar.removeFromSuperview(); XCTAssertNil(bar.layer?.animation(forKey: BreathingBar.Bar.key))
    }
}
