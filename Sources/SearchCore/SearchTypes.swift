import Foundation
import Darwin

public enum SearchItemKind: String, Codable, Sendable { case application, file, folder }

public enum SearchPaths {
    /// Foundation's resolvingSymlinks can rewrite /private/var back to /var; FSEvents uses physical paths.
    public static func canonical(_ path: String) -> String {
        guard path.hasPrefix("/") else { return path }
        var parent = path, suffix: [String] = []
        while true {
            if let pointer = realpath(parent, nil) {
                let physical = String(cString: pointer); free(pointer)
                return suffix.reversed().reduce(physical) { childrenPrefix($0) + $1 }
            }
            guard parent != "/", !parent.isEmpty else { return path }
            suffix.append((parent as NSString).lastPathComponent)
            parent = (parent as NSString).deletingLastPathComponent
        }
    }
    static func entry(_ path: String) -> String {
        guard path.hasPrefix("/"), path != "/" else { return path }
        return childrenPrefix(canonical((path as NSString).deletingLastPathComponent)) + (path as NSString).lastPathComponent
    }
    public static func isWithin(_ path: String, root: String) -> Bool {
        path == root || (root == "/" ? path.hasPrefix("/") : path.hasPrefix(root + "/"))
    }
    static func childrenPrefix(_ path: String) -> String { path == "/" ? "/" : path + "/" }
    static func parent(_ path: String) -> String { (path as NSString).deletingLastPathComponent }
    /// A real folder under exactly this name: not a symlink, nor the old case of a renamed folder.
    static func isPhysicalFolder(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR && canonical(path).utf8.elementsEqual(path.utf8)
    }
    /// Device and inode, to notice a volume that went away or was replaced during a scan.
    static func identity(_ path: String) -> [UInt64]? {
        var info = stat()
        return stat(path, &info) == 0 ? [UInt64(bitPattern: Int64(info.st_dev)), info.st_ino] : nil
    }
}

public struct SearchItem: Codable, Sendable, Equatable, Identifiable {
    public var id: String { path }
    public let path: String
    public var name: String
    public var kind: SearchItemKind
    public var alternateNames: [String]
    public var modified: TimeInterval
    public var alias: String?
    public var favorite: Bool
    public var visits: Int
    public var lastOpened: TimeInterval
    public init(path: String, name: String, kind: SearchItemKind, alternateNames: [String] = [],
                modified: TimeInterval = 0, alias: String? = nil, favorite: Bool = false,
                visits: Int = 0, lastOpened: TimeInterval = 0) {
        self.path = path; self.name = name; self.kind = kind; self.alternateNames = alternateNames
        self.modified = modified; self.alias = alias; self.favorite = favorite
        self.visits = visits; self.lastOpened = lastOpened
    }
}

public struct SearchRoot: Codable, Sendable, Equatable, Identifiable {
    public var id: String { path }
    public let path: String
    public var indexedAt: TimeInterval
    public var count: Int
    public var issue: String?
    public var available: Bool
    public init(path: String, indexedAt: TimeInterval = 0, count: Int = 0, issue: String? = nil, available: Bool = true) {
        self.path = path; self.indexedAt = indexedAt; self.count = count; self.issue = issue; self.available = available
    }
}

public struct SearchPreferences: Codable, Sendable, Equatable {
    public var roots: [String] = []
    public var includeHiddenFiles = false
    public var respectIgnoreFiles = true
    public var excludedPatterns: [String] = ["node_modules", ".git", ".build", "DerivedData", "target", "*.tmp", "*.temp", "**/Library/Caches/**", "**/Library/Application Support/**", "**/.cache/**"]
    public init() {}
}

/// Explicit scopes operate on the current index. An explicitly entered local path still
/// resolves directly, without adding or enumerating its parent folder.
public enum SearchScope: CaseIterable, Sendable {
    case all, applications, files, folders, favorites, recent

    var predicate: String? {
        switch self {
        case .all: return nil
        case .applications: return "e.kind='application'"
        case .files: return "e.kind='file'"
        case .folders: return "e.kind='folder'"
        case .favorites: return "p.favorite=1"
        case .recent: return "p.visits>0"
        }
    }

    var browseOrder: String {
        switch self {
        case .recent, .favorites: return "p.opened DESC,e.name_key,e.path"
        case .files, .folders: return "e.modified DESC,e.name_key,e.path"
        case .all, .applications: return "e.name_key,e.path"
        }
    }
}

public struct SearchResponse: Codable, Sendable {
    public let schemaVersion: Int
    public var query: String
    public var items: [SearchItem]
    public var roots: [SearchRoot]
    public var complete: Bool
    public var limited: Bool
    /// More ranked rows were available within the candidate budget. Older responses omit this field.
    public var hasMoreResults: Bool?
    public var issues: [String]
    public init(query: String, items: [SearchItem], roots: [SearchRoot] = [], complete: Bool = true, issues: [String] = [], limited: Bool = false) {
        self.schemaVersion = 1
        self.query = query; self.items = items; self.roots = roots; self.complete = complete; self.issues = issues; self.limited = limited
    }
}

public final class SearchCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    public init() {}
    public var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    public func cancel() { lock.lock(); stopped = true; lock.unlock() }
}

public enum SearchText {
    public static func normalized(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
    public static func latin(_ text: String) -> String {
        if text.unicodeScalars.allSatisfy({ $0.value < 128 }) { return normalized(text) }
        cacheLock.lock()
        if let cached = latinCache[text] { cacheLock.unlock(); return cached }
        cacheLock.unlock()
        let spelled = spellingPhrases(text)
        let value = normalized(spelled.applyingTransform(.toLatin, reverse: false) ?? spelled)
        cacheLock.lock()
        if latinCache.count > 50_000 { latinCache.removeAll(keepingCapacity: true) }
        latinCache[text] = value
        cacheLock.unlock()
        return value
    }
    /// The system transform reads one character at a time, so 音乐 comes out as "yin le". These common
    /// app and folder words have a single reading; a phrase that also occurs across other words is left out.
    /// Changing this table changes stored keys: bump `SearchStore.indexVersion`.
    private static let phrases: [String: String] = [
        "音乐": "yin yue", "音樂": "yin yue", "乐器": "yue qi", "乐谱": "yue pu", "银行": "yin hang", "銀行": "yin hang",
        "行业": "hang ye", "行情": "hang qing", "重庆": "chong qing", "重慶": "chong qing", "重复": "chong fu", "重新": "chong xin",
        "重置": "chong zhi", "重启": "chong qi", "重命名": "chong ming ming", "长度": "chang du", "长期": "chang qi", "长城": "chang cheng",
        "长沙": "chang sha", "长春": "chang chun", "长江": "chang jiang", "校长": "xiao zhang", "增长": "zeng zhang", "调查": "diao cha",
        "调度": "diao du", "成都": "cheng du", "首都": "shou du", "还原": "huan yuan", "地图": "di tu", "地址": "di zhi", "地铁": "di tie",
        "弹幕": "dan mu", "西藏": "xi zang", "厦门": "xia men"
    ]
    private static let phraseStarts = Set(phrases.keys.compactMap(\.first))
    private static func spellingPhrases(_ text: String) -> String {
        guard text.contains(where: phraseStarts.contains) else { return text }
        let chars = Array(text)
        var result = "", i = 0
        while i < chars.count {
            let match = [3, 2].lazy.filter { i + $0 <= chars.count }
                .compactMap { length in phrases[String(chars[i..<(i + length)])].map { (length, $0) } }.first
            guard let match else { result.append(chars[i]); i += 1; continue }
            if let last = result.last, last.isLetter || last.isNumber { result += " " }
            result += match.1; i += match.0
            if i < chars.count, chars[i].isLetter || chars[i].isNumber { result += " " }
        }
        return result
    }
    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var latinCache: [String: String] = [:]
    /// First letter of each word; CJK text is transliterated first so each character is a word.
    /// Cached: ranking asks for every candidate's names on each keystroke, and transliterating CJK
    /// text costs far more than the comparison.
    public static func initials(_ text: String) -> String {
        cacheLock.lock()
        if let cached = initialsCache[text] { cacheLock.unlock(); return cached }
        cacheLock.unlock()
        let words = latin(text).split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        let value = String(words.compactMap(\.first))
        cacheLock.lock()
        if initialsCache.count > 50_000 { initialsCache.removeAll(keepingCapacity: true) }
        initialsCache[text] = value
        cacheLock.unlock()
        return value
    }
    nonisolated(unsafe) private static var initialsCache: [String: String] = [:]
    /// Inverted character/three-character keys admit subsequences and typo candidates without walking the filesystem.
    static func grams(_ text: String) -> String {
        let chars = Array(normalized(text).unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
        var keys = Set(chars.map { "c" + String($0.value, radix: 16) })
        if chars.count >= 3 {
            for i in 0...(chars.count - 3) { keys.insert("g" + chars[i...i+2].map { String($0.value, radix: 16) }.joined(separator: "x")) }
        }
        return keys.sorted().joined(separator: " ")
    }
    static func matchExpression(_ query: String) -> String? {
        let parts = normalized(query).split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !parts.isEmpty else { return nil }
        // Words also hold the path. One or two letters would admit every row under a folder such as
        // /Users, which ranking then rejects, so on their own they are looked up in names only.
        let namesOnly = parts.allSatisfy { $0.count < 3 }
        return parts.map { part in
            let words = "words : \"" + part.replacingOccurrences(of: "\"", with: "\"\"") + "\"*"
            let keys = grams(part).split(separator: " ").map(String.init)
            let chars = keys.filter { $0.hasPrefix("c") }
            let triples = keys.filter { $0.hasPrefix("g") }
            var alternatives = namesOnly && !chars.isEmpty ? [] : [words]
            if namesOnly || part.count >= 2 || part.unicodeScalars.contains(where: { $0.value > 127 }), !chars.isEmpty { alternatives.append("grams : (" + chars.joined(separator: " AND ") + ")") }
            if part.count >= 5, !triples.isEmpty { alternatives.append("grams : (" + triples.joined(separator: " OR ") + ")") }
            return "(" + alternatives.joined(separator: " OR ") + ")"
        }.joined(separator: " AND ")
    }
}

/// Independent matching policy: explicit intent precedes learned frequency. No target-app code is used.
public enum SearchRanking {
    public struct Match: Sendable { public let tier: Int; public let quality: Int }
    public static func match(_ item: SearchItem, query: String) -> Match? {
        match(item, normalizedQuery: SearchText.normalized(query.trimmingCharacters(in: .whitespacesAndNewlines)))
    }
    private static func match(_ item: SearchItem, normalizedQuery q: String) -> Match? {
        guard !q.isEmpty else { return Match(tier: 0, quality: 0) }
        if let alias = item.alias, SearchText.normalized(alias) == q { return Match(tier: 100, quality: 0) }
        var best: Match?
        var names = [item.name] + item.alternateNames
        let spelled = names.filter { !$0.utf8.allSatisfy { $0 < 128 } }.map(SearchText.latin)
        names += spelled
        // Pinyin is typed without spaces: weixin is the whole of 微信, so it sits just below an exact
        // name and above names that merely start with it.
        for name in spelled {
            let compact = name.filter { !$0.isWhitespace }
            let candidate: Match?
            if compact == q { candidate = Match(tier: 88, quality: 0) }
            else if compact.hasPrefix(q) { candidate = Match(tier: 79, quality: -compact.count) }
            else if let range = compact.range(of: q) { candidate = Match(tier: 64, quality: -compact.distance(from: compact.startIndex, to: range.lowerBound)) }
            else { candidate = q.count >= 4 && typo(q, compact) ? Match(tier: 40, quality: -compact.count) : nil }
            if let candidate, best == nil || (candidate.tier, candidate.quality) > (best!.tier, best!.quality) { best = candidate }
        }
        for name in names {
            let n = SearchText.normalized(name)
            let candidate: Match?
            if n == q { return Match(tier: 90, quality: 0) }
            else if n.hasPrefix(q) { candidate = Match(tier: 80, quality: -n.count) }
            else if let range = n.range(of: q) { candidate = Match(tier: 65, quality: -n.distance(from: n.startIndex, to: range.lowerBound)) }
            else if let score = subsequence(q, in: n) { candidate = Match(tier: 50, quality: score) }
            else if q.count >= 4, typo(q, n) { candidate = Match(tier: 40, quality: -n.count) }
            else {
                let terms = q.split(whereSeparator: { $0.isWhitespace })
                candidate = terms.count > 1 && terms.allSatisfy { n.contains($0) } ? Match(tier: 60, quality: -n.count) : nil
            }
            if let candidate, best == nil || (candidate.tier, candidate.quality) > (best!.tier, best!.quality) { best = candidate }
        }
        // Word initials, with Chinese names read as pinyin: 系统设置 → xtsz, Google Chrome → gc.
        // Typing initials is deliberate, so it ranks above loose letter-by-letter matches.
        if q.count >= 2, !q.contains(" ") {
            for name in [item.name] + item.alternateNames {
                let initials = SearchText.initials(name)
                guard initials.count >= 2 else { continue }
                let candidate: Match? = initials == q ? Match(tier: 85, quality: 0) : initials.hasPrefix(q) ? Match(tier: 72, quality: -initials.count) : nil
                if let candidate, best == nil || (candidate.tier, candidate.quality) > (best!.tier, best!.quality) { best = candidate }
            }
        }
        if let alias = item.alias, SearchText.normalized(alias).hasPrefix(q), best == nil || best!.tier < 75 { best = Match(tier: 75, quality: 0) }
        if best == nil, q.count >= 3, SearchText.normalized((item.path as NSString).deletingLastPathComponent).contains(q) { return Match(tier: 20, quality: 0) }
        return best
    }
    public static func sorted(_ items: [SearchItem], query: String, limit: Int = 50, cancellation: SearchCancellation? = nil) -> [SearchItem] {
        let normalizedQuery = SearchText.normalized(query.trimmingCharacters(in: .whitespacesAndNewlines))
        let now = Date().timeIntervalSince1970
        var matches: [(item: SearchItem, match: Match, usage: Double, rank: Double)] = []
        for item in items {
            if cancellation?.isCancelled == true { return [] }
            guard let match = match(item, normalizedQuery: normalizedQuery) else { continue }
            let usage = item.visits > 0
                ? min(18, log2(Double(item.visits) + 1) * 5) * pow(0.5, max(0, now - item.lastOpened) / (14 * 86400))
                : 0
            // Keep exact names and aliases above even the most frequently opened prefix or initials.
            var rank = normalizedQuery.isEmpty || match.tier >= 90 ? Double(match.tier) : min(89, Double(match.tier) + usage)
            // A loose match on a macOS helper the person never opened goes below real apps and files.
            if !normalizedQuery.isEmpty, match.tier < 85, isUnusedSystemHelper(item) { rank -= 30 }
            matches.append((item, match, usage, rank))
        }
        return matches.sorted { a, b in
            if a.rank != b.rank { return a.rank > b.rank }
            if a.match.tier != b.match.tier { return a.match.tier > b.match.tier }
            if a.item.favorite != b.item.favorite { return a.item.favorite }
            if !normalizedQuery.isEmpty {
                let aq = Double(a.match.quality) + a.usage, bq = Double(b.match.quality) + b.usage
                if aq != bq { return aq > bq }
            }
            if a.usage != b.usage { return a.usage > b.usage }
            if a.item.kind != b.item.kind, a.item.kind == .application || b.item.kind == .application { return a.item.kind == .application }
            let order = a.item.name.localizedStandardCompare(b.item.name)
            return order == .orderedSame ? a.item.path < b.item.path : order == .orderedAscending
        }.prefix(max(0, limit)).map(\.item)
    }
    /// Most apps directly in CoreServices (ThermalTrap, NetAuthAgent…) are parts of macOS nobody opens by name.
    /// Finder and Siri live there too; the utilities people do open are in its Applications folder.
    private static func isUnusedSystemHelper(_ item: SearchItem) -> Bool {
        let folder = "/System/Library/CoreServices/"
        guard item.kind == .application, item.visits == 0, !item.favorite, item.alias == nil, item.path.hasPrefix(folder) else { return false }
        let rest = item.path.dropFirst(folder.count)
        return !rest.contains("/") && rest != "Finder.app" && rest != "Siri.app"
    }
    private static func subsequence(_ query: String, in name: String) -> Int? {
        let q = Array(query), n = Array(name)
        guard !q.isEmpty, q.count <= n.count, n.count <= 512 else { return nil }
        var i = 0, score = 0, previous = -2
        for (j, c) in n.enumerated() where i < q.count {
            if c == q[i] {
                score += (j == 0 || !n[j - 1].isLetter && !n[j - 1].isNumber ? 6 : 2) + (j == previous + 1 ? 3 : 0)
                previous = j; i += 1
            }
        }
        return i == q.count ? score - n.count : nil
    }
    private static func typo(_ query: String, _ name: String) -> Bool {
        let stem = (name as NSString).deletingPathExtension
        let words = [stem] + stem.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        return words.contains { word in
            let a = Array(query), b = Array(word)
            guard abs(a.count - b.count) <= 1, a.count <= 64, b.count <= 64 else { return false }
            if a.count == b.count {
                let differences = a.indices.filter { a[$0] != b[$0] }
                if differences.count <= 1 { return true }
                if differences.count == 2, differences[1] == differences[0] + 1 { return a[differences[0]] == b[differences[1]] && a[differences[1]] == b[differences[0]] }
                return false
            }
            let shorter = a.count < b.count ? a : b, longer = a.count < b.count ? b : a
            var i = 0, j = 0, edits = 0
            while i < shorter.count && j < longer.count {
                if shorter[i] == longer[j] { i += 1; j += 1 } else { edits += 1; j += 1 }
                if edits > 1 { return false }
            }
            return true
        }
    }
}
