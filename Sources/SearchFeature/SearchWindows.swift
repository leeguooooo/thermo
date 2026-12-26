import AppKit
import ApplicationServices
import SearchCore
import ThermoL10n

/// A window that is open right now. The list lives in memory while the search panel is up and is never stored.
struct OpenWindow: Equatable, @unchecked Sendable {
    let pid: pid_t
    let app: String
    let appPath: String?
    let title: String
    /// Nil only in tests. Accessibility elements may be used from any thread.
    var element: AXUIElement?
    var id: String { "window.\(pid).\(element.map { String(CFHash($0)) } ?? title)" }

    /// Reads other apps and may wait for them; call off the main thread. Without Accessibility access it
    /// returns nothing and does not ask: search works without it.
    static func list(of apps: [(pid: pid_t, name: String, path: String?)]) -> [OpenWindow] {
        guard AXIsProcessTrusted() else { return [] }
        return apps.flatMap { app -> [OpenWindow] in
            let element = AXUIElementCreateApplication(app.pid)
            // One hung app must not hold up the rest.
            AXUIElementSetMessagingTimeout(element, 0.2)
            guard let windows = value(element, kAXWindowsAttribute) as? [AXUIElement] else { return [] }
            return windows.prefix(40).compactMap { window in
                AXUIElementSetMessagingTimeout(window, 0.2)
                guard value(window, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole,
                      let title = (value(window, kAXTitleAttribute) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return nil }
                return OpenWindow(pid: app.pid, app: app.name, appPath: app.path, title: title, element: window)
            }
        }
    }
    func bringForward() throws {
        guard let element, let running = NSRunningApplication(processIdentifier: pid), !running.isTerminated else { throw SearchCommand.Failure.windowGone }
        AXUIElementSetMessagingTimeout(element, 1)
        if Self.value(element, kAXMinimizedAttribute) as? Bool == true {
            AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
        if running.isHidden { running.unhide() }
        guard AXUIElementPerformAction(element, kAXRaiseAction as CFString) == .success else { throw SearchCommand.Failure.windowGone }
        AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
        // Thermo is not the active app while its panel is up, so asking the other app itself is what works.
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        running.activate(options: [])
    }
    private static func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success ? value : nil
    }

    /// Every word typed has to start a word of the title or the app's name. An app's name alone lists its
    /// windows only when there are several to choose from; with one, opening the app does the same.
    static func matches(_ query: String, in windows: [OpenWindow], limit: Int = 3) -> [OpenWindow] {
        guard let words = words(query) else { return [] }
        let perApp = Dictionary(grouping: windows, by: \.pid).mapValues(\.count)
        var byTitle: [OpenWindow] = [], byApp: [OpenWindow] = []
        for window in windows {
            let title = SearchText.normalized(window.title), app = SearchText.normalized(window.app)
            let inTitle = words.map { starts($0, in: title) }
            guard zip(words, inTitle).allSatisfy({ $1 || starts($0, in: app) }) else { continue }
            // Many titles end with the app's name; that is still only the app being named.
            if words.allSatisfy({ starts($0, in: app) }) {
                if perApp[window.pid, default: 0] > 1 { byApp.append(window) }
            } else { byTitle.append(window) }
        }
        return Array((byTitle + byApp).prefix(limit))
    }
    /// Nil when too little has been typed to look through names with.
    static func words(_ query: String) -> [String]? {
        let words = SearchText.normalized(query).split(whereSeparator: \.isWhitespace).map(String.init)
        guard let longest = words.max(by: { $0.count < $1.count }), longest.count >= (longest.utf8.allSatisfy { $0 < 128 } ? 3 : 2) else { return nil }
        return words
    }
    static func starts(_ word: String, in text: String) -> Bool {
        var from = text.startIndex
        while let found = text.range(of: word, range: from..<text.endIndex) {
            guard found.lowerBound > text.startIndex else { return true }
            let before = text[text.index(before: found.lowerBound)], first = text[found.lowerBound]
            // Chinese and Japanese have no spaces between words.
            if !first.isASCII || !before.isASCII || !(before.isLetter || before.isNumber) { return true }
            from = text.index(after: found.lowerBound)
        }
        return false
    }
}

extension SearchCommand {
    static func window(_ window: OpenWindow) -> SearchCommand {
        .init(id: window.id, title: window.title, symbol: "macwindow", action: .window(window), words: [])
    }
}
