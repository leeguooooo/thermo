import AppKit
import SwiftUI

/// Mouse and keyboard input is scoped to the plot that the user focused.
struct TimelinePlotInput: NSViewRepresentable {
    let label: String
    let hint: String
    let identifier: String
    let position: CGFloat?
    let timeDescription: String
    let inspect: (CGFloat) -> Void
    let step: (Bool) -> Bool
    let resume: () -> Void

    func makeNSView(context: Context) -> Plot {
        let plot = Plot()
        plot.focusRingType = .exterior
        return plot
    }

    func updateNSView(_ view: Plot, context: Context) {
        view.inspect = inspect
        view.step = step
        view.resume = resume
        view.setAccessibilityRole(.slider)
        view.setAccessibilityMinValue(NSNumber(value: 0))
        view.setAccessibilityMaxValue(NSNumber(value: 1))
        view.setAccessibilityValue(position.map { NSNumber(value: Double($0)) })
        view.setAccessibilityValueDescription(timeDescription)
        view.setAccessibilityHelp(hint)
        view.setAccessibilityElement(true)
        view.setAccessibilityLabel(label)
        view.setAccessibilityIdentifier(identifier)
    }

    final class Plot: NSView {
        var inspect: (CGFloat) -> Void = { _ in }
        var step: (Bool) -> Bool = { _ in false }
        var resume: () -> Void = {}
        override var acceptsFirstResponder: Bool { true }
        override var focusRingMaskBounds: NSRect { bounds }
        override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4).fill() }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            inspectPosition(event)
        }
        override func mouseDragged(with event: NSEvent) { inspectPosition(event) }

        private func inspectPosition(_ event: NSEvent) {
            guard bounds.width > 0 else { return }
            let x = convert(event.locationInWindow, from: nil).x
            inspect(min(1, max(0, x / bounds.width)))
        }

        override func keyDown(with event: NSEvent) {
            guard event.modifierFlags.intersection([.control, .command, .option, .shift]).isEmpty else {
                super.keyDown(with: event)
                return
            }
            switch event.keyCode {
            case 123: _ = step(false)
            case 124: _ = step(true)
            case 53: resume()
            default: super.keyDown(with: event)
            }
        }

        override func accessibilityPerformIncrement() -> Bool { step(true) }
        override func accessibilityPerformDecrement() -> Bool { step(false) }
    }
}
