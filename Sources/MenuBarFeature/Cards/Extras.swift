// Adapted from Khizarshah01/cloche (MIT), d553ed9. See Cloche-LICENSE.txt.
import AppKit
import ApplicationServices

@available(macOS 26, *)
struct Extra: @unchecked Sendable {
    let bundleID: String
    let pid: pid_t
    let index: Int
    let title: String?
    let element: AXUIElement?
}

/// One line of another app's menu, copied so it can open under a bead.
@available(macOS 26, *)
struct MenuLine: @unchecked Sendable {
    let title: String, enabled: Bool, checked: Bool, separator: Bool
    let children: [MenuLine]
    let element: AXUIElement
}

/// Reads and presses other apps' menu bar icons. Every call here talks to another process: keep it off the main thread.
@available(macOS 26, *)
enum Extras {
    static let queue = DispatchQueue(label: "dev.thermo.cards.extras", qos: .userInitiated)

    static func attr(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }
    static func kids(_ e: AXUIElement) -> [AXUIElement] { attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
    static func text(_ e: AXUIElement, _ n: String) -> String? {
        guard let s = attr(e, n) as? String, !s.isEmpty else { return nil }
        return s
    }
    static func elements(_ pid: pid_t) -> [AXUIElement] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        guard let bar = attr(app, "AXExtrasMenuBar"), CFGetTypeID(bar) == AXUIElementGetTypeID() else { return [] }
        let found = kids(bar as! AXUIElement)
        found.forEach { AXUIElementSetMessagingTimeout($0, 0.25) }
        return found
    }

    static func menu(of x: Extra) -> [MenuLine]? {
        let all = elements(x.pid)
        guard let original = x.element, all.indices.contains(x.index), CFEqual(original, all[x.index]) else { return nil }
        let deadline = Date().addingTimeInterval(0.9)
        var count = 0
        func sub(_ e: AXUIElement) -> AXUIElement? { kids(e).first { text($0, kAXRoleAttribute) == kAXMenuRole } }
        func lines(_ m: AXUIElement, _ depth: Int) -> [MenuLine]? {
            var out: [MenuLine] = []
            for e in kids(m) {
                guard Date() < deadline else { return nil }
                count += 1; if count > 250 { return nil }
                let title = text(e, kAXTitleAttribute) ?? ""
                let on = attr(e, kAXEnabledAttribute) as? Bool ?? false
                let s = sub(e)
                if title.isEmpty, on || s != nil { continue }
                var children: [MenuLine] = []
                if let s { guard depth < 3 else { return nil }; guard let c = lines(s, depth + 1) else { return nil }; children = c }
                out.append(MenuLine(title: title, enabled: on && (s == nil || !children.isEmpty), checked: text(e, kAXMenuItemMarkCharAttribute) != nil,
                                    separator: title.isEmpty, children: children, element: e))
            }
            return out
        }
        guard let root = sub(all[x.index]), let top = lines(root, 0), top.contains(where: { !$0.separator }) else { return nil }
        return top
    }

    static func press(_ e: AXUIElement, wait: Float = 1) -> AXError {
        AXUIElementSetMessagingTimeout(e, wait)
        return AXUIElementPerformAction(e, kAXPressAction as CFString)
    }

}
