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
        var byTitle: [OpenWindow] = [], bySpelling: [OpenWindow] = [], byApp: [OpenWindow] = []
        for window in windows {
            let title = SearchText.normalized(window.title), app = SearchText.normalized(window.app)
            let inTitle = words.map { starts($0, in: title) }
            guard zip(words, inTitle).allSatisfy({ $1 || starts($0, in: app) }) else {
                if let spelled = SpelledName(window.title), words.allSatisfy({ starts($0, in: title) || starts($0, in: app) || spelled.starts(with: $0) }) { bySpelling.append(window) }
                continue
            }
            // Many titles end with the app's name; that is still only the app being named.
            if words.allSatisfy({ starts($0, in: app) }) {
                if perApp[window.pid, default: 0] > 1 { byApp.append(window) }
            } else { byTitle.append(window) }
        }
        return Array((byTitle + bySpelling + byApp).prefix(limit))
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

/// A name with Chinese in it as it is typed on a Latin keyboard: 季度计划 is found by jidujihua, jihua and jdjh.
struct SpelledName: Equatable, Sendable {
    private let letters: [UInt8]
    /// Where each syllable or word begins in `letters`.
    private let begins: [Int]

    /// Nil for a name that is already typed as it is written.
    init?(_ name: String) {
        guard name.contains(where: { !$0.isASCII }) else { return nil }
        var letters: [UInt8] = [], begins: [Int] = []
        for word in SearchText.latin(name).split(whereSeparator: { !$0.isLetter && !$0.isNumber }) where word.utf8.allSatisfy({ $0 < 128 }) {
            begins.append(letters.count); letters += word.utf8
        }
        guard !begins.isEmpty else { return nil }
        self.letters = letters; self.begins = begins
    }
    /// The word starts at a syllable, or is the first letters of the name's syllables from its beginning.
    func starts(with word: String) -> Bool {
        let word = Array(word.utf8)
        guard let first = word.first, first < 128 else { return false }
        for begin in begins where letters[begin] == first && letters.count - begin >= word.count {
            if letters[begin..<(begin + word.count)].elementsEqual(word) { return true }
        }
        return word.count >= 3 && word.count <= begins.count && zip(word, begins).allSatisfy { $0 == letters[$1] }
    }
}

extension SearchCommand {
    static func window(_ window: OpenWindow) -> SearchCommand {
        .init(id: window.id, title: window.title, symbol: "macwindow", action: .window(window), words: [])
    }
}
