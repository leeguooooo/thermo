import AppKit
import ApplicationServices

// The Accessibility order and workarounds here follow Rectangle (MIT, see THIRD_PARTY_LICENSES).

/// Whose window to arrange, read on the main thread when the request is made.
struct WindowTarget: Equatable, Sendable {
    var pid: pid_t
    /// VoiceOver or Switch Control is in use and relies on the app's enhanced interface.
    var assistiveTechnology = false
}

struct AXArrangeableWindow: ArrangeableWindow {
    private struct Identity: Hashable {
        let element: AXUIElement
        static func == (a: Self, b: Self) -> Bool { CFEqual(a.element, b.element) }
        func hash(into hasher: inout Hasher) { hasher.combine(CFHash(element)) }
    }
    private static let enhancedInterface = "AXEnhancedUserInterface"
    private let app: AXUIElement
    private let window: AXUIElement
    private let assistiveTechnology: Bool

    static func front(of target: WindowTarget) throws -> AXArrangeableWindow {
        guard AXIsProcessTrusted() else { throw WindowRefusal.noPermission }
        let app = AXUIElementCreateApplication(target.pid)
        // An app that hangs must not hold the queue for the system default of several seconds.
        AXUIElementSetMessagingTimeout(app, 1)
        for attribute in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            var value: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(app, attribute as CFString, &value)
            if status == .cannotComplete { throw WindowRefusal.notResponding }
            if status == .apiDisabled { throw WindowRefusal.noPermission }
            if status == .success, let window = element(value) {
                AXUIElementSetMessagingTimeout(window, 1)
                return .init(app: app, window: window, assistiveTechnology: target.assistiveTechnology)
            }
        }
        throw WindowRefusal.noWindow
    }

    var identity: AnyHashable { AnyHashable(Identity(element: window)) }

    func check() throws {
        let role = Self.value(window, kAXRoleAttribute) as? String, subrole = Self.value(window, kAXSubroleAttribute) as? String
        // Some apps report a standard window with another role.
        guard role == kAXWindowRole || subrole == kAXStandardWindowSubrole else {
            throw role == nil ? WindowRefusal.notResponding : .unsupported
        }
        if Self.value(window, "AXFullScreen") as? Bool == true { throw WindowRefusal.fullScreen }
        if Self.value(window, kAXMinimizedAttribute) as? Bool == true { throw WindowRefusal.noWindow }
    }

    var canResize: Bool {
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(window, kAXSizeAttribute as CFString, &settable) == .success else { return true }
        return settable.boolValue
    }

    func frame() -> CGRect? {
        var origin = CGPoint.zero, size = CGSize.zero
        guard let position = Self.axValue(window, kAXPositionAttribute), AXValueGetValue(position, .cgPoint, &origin),
              let extent = Self.axValue(window, kAXSizeAttribute), AXValueGetValue(extent, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }
    func setPosition(_ value: CGPoint) {
        var value = value
        if let boxed = AXValueCreate(.cgPoint, &value) { AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, boxed) }
    }
    func setSize(_ value: CGSize) {
        var value = value
        if let boxed = AXValueCreate(.cgSize, &value) { AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, boxed) }
    }
    /// With the enhanced interface on, some apps animate every change and end up at the wrong frame.
    /// It is switched off for the change and back on, unless assistive technology needs it.
    func adjusting(_ changes: () -> Void) {
        let suspend = !assistiveTechnology && Self.value(app, Self.enhancedInterface) as? Bool == true
        if suspend { AXUIElementSetAttributeValue(app, Self.enhancedInterface as CFString, kCFBooleanFalse) }
        changes()
        if suspend { AXUIElementSetAttributeValue(app, Self.enhancedInterface as CFString, kCFBooleanTrue) }
    }

    private static func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success ? value : nil
    }
    private static func element(_ value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }
    private static func axValue(_ element: AXUIElement, _ attribute: String) -> AXValue? {
        guard let value = value(element, attribute), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        return (value as! AXValue)
    }
}
