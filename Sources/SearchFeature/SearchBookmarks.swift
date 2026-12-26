import AppKit
import SearchCore
import ThermoL10n

/// A bookmark saved in one of the browsers on this Mac. Read from the browser's own file when the search
/// panel opens, kept in memory while it is up, never stored or changed.
struct BrowserBookmark: Equatable, Sendable {
    let title: String
    let url: URL
    let browser: String
    /// The bookmark opens where it was saved, not in whichever browser is the default.
    let browserID: String
    /// Title and site name ready for matching: thousands of bookmarks are looked through at each key press.
    let key: String
    let spelled: SpelledName?

    init(title: String, url: URL, browser: String, browserID: String) {
        self.title = title; self.url = url; self.browser = browser; self.browserID = browserID
        var host = url.host ?? ""
        if host.hasPrefix("www.") { host.removeFirst(4) }
        key = SearchText.normalized(title + " " + host)
        spelled = SpelledName(title)
    }

    private static let chromium = [
        ("Chrome", "com.google.Chrome", "Google/Chrome"), ("Edge", "com.microsoft.edgemac", "Microsoft Edge"),
        ("Brave", "com.brave.Browser", "BraveSoftware/Brave-Browser"), ("Vivaldi", "com.vivaldi.Vivaldi", "Vivaldi"),
        ("Chromium", "org.chromium.Chromium", "Chromium"), ("Arc", "company.thebrowser.Browser", "Arc/User Data"),
    ]

    /// Reads files; call off the main thread. Safari's are only readable with Full Disk Access, which is not asked for.
    static func list(home: String = NSHomeDirectory()) -> [BrowserBookmark] {
        var found: [BrowserBookmark] = [], seen = Set<String>()
        func add(_ title: String, _ address: String, _ browser: String, _ id: String) {
            guard found.count < 20_000, let url = URL(string: address), ["http", "https"].contains(url.scheme?.lowercased()), url.host != nil,
                  seen.insert(id + address).inserted else { return }
            let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
            found.append(.init(title: title.isEmpty ? address : title, url: url, browser: browser, browserID: id))
        }
        for (name, id, folder) in chromium {
            let root = home + "/Library/Application Support/" + folder
            let profiles = ((try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []).filter { $0 == "Default" || $0.hasPrefix("Profile ") }
            // Bookmarks of a signed-in account are kept in a file of their own.
            for profile in profiles.sorted() { for file in ["Bookmarks", "AccountBookmarks"] {
                guard let data = data(root + "/" + profile + "/" + file),
                      let roots = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["roots"] as? [String: Any] else { continue }
                walk(roots.keys.sorted().compactMap { roots[$0] as? [String: Any] }, children: "children") {
                    if $0["type"] as? String == "url" { add($0["name"] as? String ?? "", $0["url"] as? String ?? "", name, id) }
                }
            } }
        }
        if let data = data(home + "/Library/Safari/Bookmarks.plist"),
           let root = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] {
            walk([root], children: "Children") {
                if let address = $0["URLString"] as? String { add(($0["URIDictionary"] as? [String: Any])?["title"] as? String ?? "", address, "Safari", "com.apple.Safari") }
            }
        }
        return found
    }
    private static func data(_ path: String) -> Data? {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int, size <= 64 << 20 else { return nil }
        return FileManager.default.contents(atPath: path)
    }
    private static func walk(_ nodes: [[String: Any]], children: String, _ visit: ([String: Any]) -> Void) {
        var left = Array(nodes.reversed())
        while let node = left.popLast() {
            visit(node)
            left += ((node[children] as? [[String: Any]]) ?? []).reversed()
        }
    }

    /// Every word typed has to start a word of the title or the site's name.
    static func matches(_ query: String, in bookmarks: [BrowserBookmark], limit: Int = 3) -> [BrowserBookmark] {
        guard let words = OpenWindow.words(query) else { return [] }
        var found: [BrowserBookmark] = [], bySpelling: [BrowserBookmark] = []
        for bookmark in bookmarks {
            if words.allSatisfy({ OpenWindow.starts($0, in: bookmark.key) }) {
                found.append(bookmark)
                if found.count == limit { break }
            } else if bySpelling.count < limit, let spelled = bookmark.spelled,
                      words.allSatisfy({ spelled.starts(with: $0) || OpenWindow.starts($0, in: bookmark.key) }) {
                bySpelling.append(bookmark)
            }
        }
        return Array((found + bySpelling).prefix(limit))
    }

    func open() throws {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: browserID) else {
            guard NSWorkspace.shared.open(url) else { throw SearchCommand.Failure.unavailable }
            return
        }
        let configuration = NSWorkspace.OpenConfiguration(); configuration.activates = true
        NSWorkspace.shared.open([url], withApplicationAt: app, configuration: configuration)
    }
}

extension SearchCommand {
    static func bookmark(_ bookmark: BrowserBookmark) -> SearchCommand {
        .init(id: "bookmark." + bookmark.browserID + bookmark.url.absoluteString, title: bookmark.title, symbol: "bookmark", action: .bookmark(bookmark), words: [])
    }
}
