import Foundation

public enum ApplicationCatalog {
    public struct Report: Sendable {
        public var items: [SearchItem]
        public var issues: [String]
        /// False when a whole application folder could not be read, or the scan was cancelled.
        public var complete = true
        /// Items that exist but could not be read; their previous entries should be kept.
        public var unreadable: [String] = []
    }
    public static var defaultRoots: [URL] {
        // Safari lives in the App cryptex; its /Applications link carries the hidden flag, so the
        // scan (which skips hidden items) only finds it through the cryptex directory.
        ["/Applications", "/System/Applications", "/System/Cryptexes/App/System/Applications", "/System/Library/CoreServices",
         NSHomeDirectory() + "/Applications"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    }
    static func item(at url: URL, languages: [String] = Locale.preferredLanguages) -> SearchItem? {
        guard let bundle = Bundle(url: url), let info = bundle.infoDictionary else { return nil }
        let fileName = url.deletingPathExtension().lastPathComponent
        let localized = localizedNames(of: bundle, languages: languages)
        let display = localized.first ?? bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String ?? fileName
        var names = [fileName] + localized
        for key in ["CFBundleName", "CFBundleDisplayName", "CFBundleExecutable", "CFBundleIdentifier"] {
            if let value = info[key] as? String, !value.isEmpty { names.append(value) }
        }
        return SearchItem(path: SearchPaths.entry(url.path), name: display, kind: .application, alternateNames: Array(Set(names)).sorted())
    }

    /// Display names in the user's preferred languages, most preferred first.
    ///
    /// Foundation localizes another bundle's Info.plist for the *calling process's* localizations,
    /// so a helper or CLI without Chinese resources reads "Calculator" even on a Chinese system.
    /// Read the tables directly instead: `InfoPlist.loctable` (one plist holding every language,
    /// used by system apps since macOS 13) and the classic `<lang>.lproj/InfoPlist.strings`.
    static func localizedNames(of bundle: Bundle, languages: [String]) -> [String] {
        var tables: [String: [String: Any]] = [:]
        if let url = bundle.url(forResource: "InfoPlist", withExtension: "loctable"),
           let all = NSDictionary(contentsOf: url) as? [String: Any] {
            for (language, value) in all { if let table = value as? [String: Any] { tables[language] = table } }
        }
        // An app can ship dozens of languages; only the tables of the preferred ones are opened.
        var available = Array(Set(bundle.localizations).union(tables.keys)).sorted()
        func code(_ language: String) -> String? {
            Locale(identifier: Locale.canonicalLanguageIdentifier(from: language)).language.languageCode?.identifier
        }
        func table(for language: String) -> [String: Any]? {
            // A localization without its own table gives way to the next best one of the same language.
            // Foundation can return "en" for an empty list. Only try a real
            // candidate, so every failed lookup shrinks the search space.
            while !available.isEmpty,
                  let match = Bundle.preferredLocalizations(from: available, forPreferences: [language]).first,
                  available.contains(match), code(match) == code(language) {
                if let table = tables[match] { return table }
                if let url = bundle.url(forResource: "InfoPlist", withExtension: "strings", subdirectory: nil, localization: match),
                   let table = NSDictionary(contentsOf: url) as? [String: Any] { tables[match] = table; return table }
                available.removeAll { $0 == match }
            }
            return nil
        }
        var names: [String] = []
        for language in languages {
            // Match each preferred language on its own so zh-Hans and zh-Hant both contribute.
            guard let table = table(for: language) else { continue }
            for key in ["CFBundleDisplayName", "CFBundleName"] {
                if let name = table[key] as? String {
                    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty, !names.contains(trimmed) { names.append(trimmed) }
                }
            }
        }
        return names
    }
    /// Whether a changed path can add, remove or rename an app. Inside a bundle only Info.plist matters;
    /// an update writes thousands of other files there.
    static func affectsCatalog(_ path: String) -> Bool {
        let parts = path.split(separator: "/")
        guard let app = parts.firstIndex(where: { $0.lowercased().hasSuffix(".app") }) else { return true }
        let inner = parts[(app + 1)...]
        return inner.isEmpty || inner.elementsEqual(["Contents"]) || inner.elementsEqual(["Contents", "Info.plist"])
    }
    /// Grouping folders deeper than this are not searched for apps (Unity Hub's editors sit at depth 5).
    static let maximumDepth = 6
    public static func scan(roots: [URL] = defaultRoots, cancellation: SearchCancellation? = nil) -> Report {
        var items: [SearchItem] = [], issues: [String] = [], seen = Set<String>()
        var complete = true, unreadablePaths: [String] = []
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey]
        // The enumerator reads entries in bulk, never descends into packages (.app internals) or
        // through symlinks, so a big grouping folder such as /Applications/Unity costs one pass of
        // directory listings instead of a stat and a realpath per file.
        for root in roots {
            guard cancellation?.isCancelled != true else { break }
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else { continue }
            var unreadable = false
            guard let walk = fm.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants],
                                           errorHandler: { url, _ in
                if url.path == root.path { unreadable = true } else { unreadablePaths.append(SearchPaths.entry(url.path)) }
                return true
            }) else {
                issues.append("Could not read applications in " + root.path); complete = false; continue
            }
            while let url = walk.nextObject() as? URL {
                if cancellation?.isCancelled == true { break }
                // Only call skipDescendants() for a directory the enumerator would enter: on a
                // package or file it carries over and skips the next folder instead.
                if url.pathExtension.lowercased() == "app" {
                    let path = SearchPaths.entry(url.path)
                    guard seen.insert(path).inserted else { continue }
                    guard let item = item(at: url) else { issues.append("Could not read application metadata: " + url.path); unreadablePaths.append(path); continue }
                    items.append(item)
                    continue
                }
                guard walk.level >= maximumDepth, let values = try? url.resourceValues(forKeys: Set(keys)),
                      values.isDirectory == true, values.isSymbolicLink != true, values.isPackage != true else { continue }
                walk.skipDescendants()
            }
            if unreadable { issues.append("Could not read applications in " + root.path); complete = false }
        }
        if cancellation?.isCancelled == true { issues.append("Application scan cancelled."); complete = false }
        return Report(items: items, issues: issues, complete: complete, unreadable: unreadablePaths)
    }
}

/// An ignore rule is scoped to its containing directory. Excluded directories are not descended.
struct SearchIgnoreRule {
    static let fileNames = [".gitignore", ".ignore", ".thermoignore"]
    static func load(in directory: String) -> [SearchIgnoreRule] {
        fileNames.flatMap { name -> [SearchIgnoreRule] in
            let path = SearchPaths.childrenPrefix(directory) + name
            // Ignore files must be regular non-symlink files, and bounded before reading.
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: path), attrs[.type] as? FileAttributeType == .typeRegular,
                  let size = attrs[.size] as? NSNumber, size.intValue <= 65536,
                  let handle = FileHandle(forReadingAtPath: path) else { return [] }
            defer { try? handle.close() }
            guard let data = try? handle.read(upToCount: 65537), data.count <= 65536, let text = String(data: data, encoding: .utf8) else { return [] }
            return text.components(separatedBy: "\n").compactMap { SearchIgnoreRule($0, base: directory) }
        }
    }
    static func ignores(_ path: String, directory: Bool, rules: [SearchIgnoreRule]) -> Bool {
        rules.last { $0.matches(path, directory: directory) }.map { !$0.negated } ?? false
    }
    let base: String
    let negated: Bool
    let directoryOnly: Bool
    let expression: NSRegularExpression
    init?(_ line: String, base: String) {
        var pattern = line.trimmingCharacters(in: .newlines)
        while pattern.hasSuffix(" ") {
            let prefix = pattern.dropLast()
            if prefix.reversed().prefix(while: { $0 == "\\" }).count % 2 == 1 { break }
            pattern.removeLast()
        }
        guard !pattern.isEmpty, !pattern.hasPrefix("#") else { return nil }
        self.base = base
        negated = pattern.hasPrefix("!"); if negated { pattern.removeFirst() }
        if pattern.hasPrefix("\\#") || pattern.hasPrefix("\\!") { pattern.removeFirst() }
        directoryOnly = pattern.hasSuffix("/"); if directoryOnly { pattern.removeLast() }
        let anchored = pattern.hasPrefix("/"); if anchored { pattern.removeFirst() }
        guard !pattern.isEmpty else { return nil }
        let containsSlash = pattern.contains("/")
        var regex = anchored || containsSlash ? "^" : "(?:^|/)"
        let chars = Array(pattern); var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "*" {
                if i + 1 < chars.count, chars[i + 1] == "*" {
                    i += 1
                    if i + 1 < chars.count, chars[i + 1] == "/" { regex += "(?:.*/)?"; i += 1 } else { regex += ".*" }
                } else { regex += "[^/]*" }
            } else if c == "?" { regex += "[^/]" }
            else if c == "[" {
                var end = i + 1
                if end < chars.count, chars[end] == "!" || chars[end] == "^" { end += 1 }
                if end < chars.count, chars[end] == "]" { end += 1 }
                while end < chars.count, chars[end] != "]" { end += chars[end] == "\\" && end + 1 < chars.count ? 2 : 1 }
                if end < chars.count {
                    var content = String(chars[(i + 1)..<end])
                    if content.hasPrefix("!") { content = "^" + content.dropFirst() }
                    regex += "[" + content.replacingOccurrences(of: "[", with: "\\[") + "]"
                    i = end
                } else { regex += "\\[" }
            }
            else if c == "\\", i + 1 < chars.count { i += 1; regex += NSRegularExpression.escapedPattern(for: String(chars[i])) }
            else { regex += NSRegularExpression.escapedPattern(for: String(c)) }
            i += 1
        }
        regex += "(?:/|$)"
        guard let expression = try? NSRegularExpression(pattern: regex) else { return nil }
        self.expression = expression
    }
    func matches(_ path: String, directory: Bool) -> Bool {
        let prefix = SearchPaths.childrenPrefix(base)
        guard path.hasPrefix(prefix), !directoryOnly || directory else { return false }
        let relative = String(path.dropFirst(prefix.count))
        return expression.firstMatch(in: relative, range: NSRange(relative.startIndex..., in: relative)) != nil
    }
}

/// Decides whether a changed path can appear in a root's index, with the scanner's rules, so that churn in
/// node_modules, .git or a hidden folder is dropped before it is queued. Not thread-safe.
final class SearchPathFilter {
    let root: String
    let preferences: SearchPreferences
    private let excludedPath: String
    private let defaults: [SearchIgnoreRule]
    /// Rules that apply to a folder's children; nil when the folder itself is not indexed.
    private var folders: [String: [SearchIgnoreRule]?] = [:]
    init(root: String, preferences: SearchPreferences, excluding excludedPath: String) {
        self.root = root; self.preferences = preferences; self.excludedPath = excludedPath
        defaults = preferences.excludedPatterns.compactMap { SearchIgnoreRule($0, base: root) }
    }
    /// Folder attributes and ignore files may have changed since they were read.
    func reset() { folders.removeAll() }
    func accepts(_ path: String, directory: Bool) -> Bool {
        guard path != root else { return true }
        guard SearchPaths.isWithin(path, root: root), !SearchPaths.isWithin(path, root: excludedPath), !hidden(path),
              let rules = rules(in: SearchPaths.parent(path)) else { return false }
        return !SearchIgnoreRule.ignores(path, directory: directory, rules: rules)
    }
    func acceptsChildren(of folder: String) -> Bool { rules(in: folder) != nil }
    private func hidden(_ path: String) -> Bool { !preferences.includeHiddenFiles && (path as NSString).lastPathComponent.hasPrefix(".") }
    private func rules(in folder: String) -> [SearchIgnoreRule]? {
        if let known = folders[folder] { return known }
        let result = readRules(in: folder)
        folders.updateValue(result, forKey: folder)
        return result
    }
    private func readRules(in folder: String) -> [SearchIgnoreRule]? {
        let own = { self.preferences.respectIgnoreFiles ? SearchIgnoreRule.load(in: folder) : [] }
        if folder == root { return defaults + own() }
        guard SearchPaths.isWithin(folder, root: root), !hidden(folder), let inherited = rules(in: SearchPaths.parent(folder)),
              !SearchIgnoreRule.ignores(folder, directory: true, rules: inherited) else { return nil }
        let values = try? URL(fileURLWithPath: folder, isDirectory: true).resourceValues(forKeys: [.isHiddenKey, .isPackageKey])
        if values?.isPackage == true || !preferences.includeHiddenFiles && values?.isHidden == true { return nil }
        return inherited + own()
    }
}

public enum SearchFileScanner {
    public struct Report: Sendable {
        public var count: Int
        public var complete: Bool
        public var available: Bool
        public var issues: [String]
        /// Entries that were not seen may be removed, except below `unreadable`.
        public var reconcilable = false
        /// Paths that exist but could not be read.
        public var unreadable: [String] = []
        /// Child folders that were read when the scan was limited by `descend`.
        var descended: Set<String> = []
    }
    private enum Failure { case missing, denied, other }
    /// Only a refused path is known to leave the rest of a scan intact; a failing disk or network volume is not.
    private static func failure(_ error: Error) -> Failure {
        let error = error as NSError
        switch (error.domain, error.code) {
        case (NSCocoaErrorDomain, NSFileReadNoSuchFileError), (NSCocoaErrorDomain, NSFileNoSuchFileError), (NSPOSIXErrorDomain, Int(ENOENT)): return .missing
        case (NSCocoaErrorDomain, NSFileReadNoPermissionError), (NSPOSIXErrorDomain, Int(EACCES)), (NSPOSIXErrorDomain, Int(EPERM)): return .denied
        default: return .other
        }
    }
    /// Reads names and filesystem metadata only. Never opens file contents or follows directory symlinks.
    /// `descend` limits the scan to the direct children of `scope` and the child folders it returns true for.
    public static func scan(root: URL, scope: URL? = nil, preferences: SearchPreferences, cancellation: SearchCancellation,
                            excludingPaths: [String] = [], descend: ((String) throws -> Bool)? = nil,
                            emit: ([SearchItem]) throws -> Void) throws -> Report {
        let root = URL(fileURLWithPath: SearchPaths.canonical(root.path), isDirectory: true)
        let scope = scope.map { URL(fileURLWithPath: SearchPaths.canonical($0.path), isDirectory: true) }
        let excludingPaths = excludingPaths.map(SearchPaths.canonical)
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey, .isPackageKey]
        var issues: [String] = [], count = 0, batch: [SearchItem] = []
        var reconcilable = true, unreadable: [String] = [], descended = Set<String>()
        func note(_ message: String, _ path: String, _ error: Error) {
            switch failure(error) {
            case .missing: return  // Deleted while the scan ran.
            case .denied: unreadable.append(path)
            case .other: reconcilable = false
            }
            if issues.count < 32 { issues.append(message + path) }
        }
        let identity = SearchPaths.identity(root.path)
        guard let rootInfo = try? root.resourceValues(forKeys: [.isDirectoryKey]), rootInfo.isDirectory == true,
              fm.isReadableFile(atPath: root.path) else {
            return Report(count: 0, complete: false, available: false, issues: ["Search folder is unavailable: " + root.path])
        }
        var options: FileManager.DirectoryEnumerationOptions = [.skipsPackageDescendants]
        if !preferences.includeHiddenFiles { options.insert(.skipsHiddenFiles) }
        let scanRoot = scope ?? root
        guard SearchPaths.isWithin(scanRoot.path, root: root.path) else { throw SearchFailure("Search scope is outside its configured folder.") }
        guard let enumerator = fm.enumerator(at: scanRoot, includingPropertiesForKeys: Array(keys), options: options, errorHandler: { url, error in
            note("Could not read ", url.path, error)
            return true
        }) else { return Report(count: 0, complete: false, available: false, issues: ["Could not read " + root.path]) }
        var scopedRules: [(String, [SearchIgnoreRule])] = []
        let defaults = preferences.excludedPatterns.compactMap { SearchIgnoreRule($0, base: root.path) }
        func rules(in directory: URL) -> [SearchIgnoreRule] {
            preferences.respectIgnoreFiles ? SearchIgnoreRule.load(in: directory.path) : []
        }
        scopedRules.append((root.path, rules(in: root)))
        if scanRoot.path != root.path {
            let relative = scanRoot.path.dropFirst(SearchPaths.childrenPrefix(root.path).count).split(separator: "/")
            var parent = root
            for component in relative {
                parent.appendPathComponent(String(component))
                // The enumerator only skips hidden and package folders below its starting point.
                let values = try? parent.resourceValues(forKeys: [.isHiddenKey, .isPackageKey])
                if SearchIgnoreRule.ignores(parent.path, directory: true, rules: defaults + scopedRules.flatMap(\.1))
                    || values?.isPackage == true || !preferences.includeHiddenFiles && values?.isHidden == true {
                    return Report(count: 0, complete: true, available: true, issues: [], reconcilable: true)
                }
                scopedRules.append((parent.path, rules(in: parent)))
            }
        }
        while let url = enumerator.nextObject() as? URL {
            if cancellation.isCancelled { return Report(count: count, complete: false, available: true, issues: issues + ["Search indexing cancelled."]) }
            if excludingPaths.contains(where: { SearchPaths.isWithin(url.path, root: $0) }) { enumerator.skipDescendants(); continue }
            let values: URLResourceValues
            do { values = try url.resourceValues(forKeys: keys) } catch { note("Could not inspect ", url.path, error); continue }
            let directory = values.isDirectory == true
            // On a package the enumerator would not enter, skipDescendants() skips the next folder instead.
            let entered = directory && values.isPackage != true
            while let last = scopedRules.last, !SearchPaths.isWithin(url.path, root: last.0) { scopedRules.removeLast() }
            let ignored = SearchIgnoreRule.ignores(url.path, directory: directory, rules: defaults + scopedRules.flatMap(\.1))
            if ignored || directory && values.isSymbolicLink == true {
                if entered { enumerator.skipDescendants() }; continue
            }
            if directory, url.pathExtension == "app" {
                if entered { enumerator.skipDescendants() }
                if var app = ApplicationCatalog.item(at: url) {
                    app.modified = values.contentModificationDate?.timeIntervalSince1970 ?? 0
                    batch.append(app)
                } else {
                    if issues.count < 32 { issues.append("Could not read application metadata: " + url.path) }
                    unreadable.append(url.path)
                    continue
                }
            } else {
                batch.append(SearchItem(path: url.path, name: url.lastPathComponent, kind: directory ? .folder : .file,
                                        modified: values.contentModificationDate?.timeIntervalSince1970 ?? 0))
            }
            count += 1
            if entered, url.pathExtension != "app" {
                if let descend, enumerator.level == 1 {
                    if try descend(url.path) { descended.insert(url.path) } else { enumerator.skipDescendants() }
                }
                if descend == nil || enumerator.level > 1 || descended.contains(url.path) { scopedRules.append((url.path, rules(in: url))) }
            }
            if batch.count == 256 { try emit(batch); batch.removeAll(keepingCapacity: true) }
        }
        if !batch.isEmpty { try emit(batch) }
        // A volume that disconnected during the scan looks like a folder with fewer files.
        guard let identity, SearchPaths.identity(root.path) == identity, fm.isReadableFile(atPath: root.path) else {
            return Report(count: count, complete: false, available: false, issues: ["Search folder is unavailable: " + root.path])
        }
        return Report(count: count, complete: issues.isEmpty, available: true, issues: issues, reconcilable: reconcilable, unreadable: unreadable, descended: descended)
    }
}
