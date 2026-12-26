import Foundation
import CSQLite

public struct SearchFailure: Error, CustomStringConvertible, LocalizedError, Sendable {
    public var errorDescription: String? { description }
    public let description: String
    public init(_ description: String) { self.description = description }
}

/// One private, rebuildable local index. Each process has its own connection; WAL permits CLI readers.
public final class SearchStore: @unchecked Sendable {
    public let directory: URL
    private var db: OpaquePointer?
    private let lock = NSRecursiveLock()
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    /// Version of the stored search keys. Rows of an older version are derived again by the next full scan.
    static let indexVersion = 2
    private var keysCurrent = false
    public static var defaultDirectory: URL {
        if let path = ProcessInfo.processInfo.environment["THERMO_SEARCH_DATA_DIR"], path.hasPrefix("/") { return URL(fileURLWithPath: path, isDirectory: true) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Thermo/Search", isDirectory: true)
    }
    public init(directory: URL = SearchStore.defaultDirectory) throws {
        let directory = URL(fileURLWithPath: SearchPaths.canonical(directory.path), isDirectory: true)
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let path = directory.appendingPathComponent("index.sqlite").path
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            let message = errorText(); if let db { sqlite3_close(db) }; db = nil; throw SearchFailure(message)
        }
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
            sqlite3_busy_timeout(db, 1500)
            try execute("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON; PRAGMA trusted_schema=OFF;")
            let version = try storedVersion()
            // No virtual-table triggers: trusted_schema=OFF is kept for the entire connection.
            try execute("""
                CREATE TABLE IF NOT EXISTS entries(path TEXT PRIMARY KEY,root TEXT NOT NULL,name TEXT NOT NULL,
                    kind TEXT NOT NULL,alternate TEXT NOT NULL,modified REAL NOT NULL,name_key TEXT NOT NULL,
                    words TEXT NOT NULL,grams TEXT NOT NULL,seen TEXT NOT NULL);
                CREATE INDEX IF NOT EXISTS entries_root ON entries(root);
                CREATE INDEX IF NOT EXISTS entries_name ON entries(name_key);
                CREATE INDEX IF NOT EXISTS entries_kind_modified ON entries(kind,modified DESC);
                DROP INDEX IF EXISTS entries_kind;
                CREATE TABLE IF NOT EXISTS roots(path TEXT PRIMARY KEY,indexed REAL NOT NULL DEFAULT 0,
                    count INTEGER NOT NULL DEFAULT 0,issue TEXT,available INTEGER NOT NULL DEFAULT 1);
                CREATE TABLE IF NOT EXISTS item_preferences(path TEXT PRIMARY KEY,alias TEXT,favorite INTEGER NOT NULL DEFAULT 0,
                    visits INTEGER NOT NULL DEFAULT 0,opened REAL NOT NULL DEFAULT 0);
                CREATE TABLE IF NOT EXISTS configuration(key TEXT PRIMARY KEY,value TEXT NOT NULL);
                CREATE VIRTUAL TABLE IF NOT EXISTS filenames USING fts5(path UNINDEXED,words,grams,tokenize='unicode61 remove_diacritics 2');
                CREATE TEMP TABLE scan_seen(generation TEXT NOT NULL,entry INTEGER NOT NULL,PRIMARY KEY(generation,entry)) WITHOUT ROWID;
                """)
            if version == 0 { try markKeysCurrent() } else { keysCurrent = version == Self.indexVersion }
        } catch { sqlite3_close(db); db = nil; throw error }
    }
    deinit { if let db { sqlite3_close(db) } }
    private func errorText() -> String { db.map { String(cString: sqlite3_errmsg($0)) } ?? "Could not open the search index." }
    private func synchronized<T>(_ action: () throws -> T) rethrows -> T { lock.lock(); defer { lock.unlock() }; return try action() }
    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw SearchFailure(errorText()) }
    }
    private func statement(_ sql: String, _ values: [String?] = []) throws -> OpaquePointer {
        var s: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK, let s else { throw SearchFailure(errorText()) }
        for (i, value) in values.enumerated() {
            let result = value.map { sqlite3_bind_text(s, Int32(i + 1), $0, -1, transient) } ?? sqlite3_bind_null(s, Int32(i + 1))
            if result != SQLITE_OK { sqlite3_finalize(s); throw SearchFailure(errorText()) }
        }
        return s
    }
    private func run(_ sql: String, _ values: [String?] = []) throws {
        let s = try statement(sql, values); defer { sqlite3_finalize(s) }
        guard sqlite3_step(s) == SQLITE_DONE else { throw SearchFailure(errorText()) }
    }
    private func text(_ s: OpaquePointer, _ index: Int32) -> String { sqlite3_column_text(s, index).map { String(cString: $0) } ?? "" }
    private func transaction<T>(_ action: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do { let value = try action(); try execute("COMMIT"); return value }
        catch { try? execute("ROLLBACK"); throw error }
    }
    private func storedVersion() throws -> Int {
        let s = try statement("PRAGMA user_version"); defer { sqlite3_finalize(s) }
        guard sqlite3_step(s) == SQLITE_ROW else { throw SearchFailure(errorText()) }
        return Int(sqlite3_column_int64(s, 0))
    }
    /// Call after every folder was scanned, so later scans can skip deriving keys for unchanged rows.
    func markKeysCurrent() throws {
        try synchronized {
            guard !keysCurrent else { return }
            try execute("PRAGMA user_version=\(Self.indexVersion)"); keysCurrent = true
        }
    }
    public func preferences() throws -> SearchPreferences {
        try synchronized {
            let s = try statement("SELECT value FROM configuration WHERE key='preferences'"); defer { sqlite3_finalize(s) }
            let rc = sqlite3_step(s)
            if rc == SQLITE_DONE { return SearchPreferences() }
            guard rc == SQLITE_ROW else { throw SearchFailure(errorText()) }
            return try JSONDecoder().decode(SearchPreferences.self, from: Data(text(s, 0).utf8))
        }
    }
    public func savePreferences(_ preferences: SearchPreferences) throws {
        try synchronized {
            var preferences = preferences
            guard preferences.roots.allSatisfy({ $0.hasPrefix("/") && !$0.contains("\0") }) else { throw SearchFailure("Choose an absolute folder path.") }
            preferences.roots = preferences.roots.map(SearchPaths.canonical)
            let roots = preferences.roots
            for (i, root) in roots.enumerated() {
                guard root.hasPrefix("/"), !root.contains("\0") else { throw SearchFailure("Choose an absolute folder path.") }
                if roots.enumerated().contains(where: { j, other in j != i && SearchPaths.isWithin(root, root: other) }) {
                    throw SearchFailure("These search folders overlap. Keep the outer folder or choose separate folders.")
                }
            }
            guard preferences.excludedPatterns.count <= 256, preferences.excludedPatterns.allSatisfy({ $0.count <= 512 }) else { throw SearchFailure("Too many or overly long exclusion patterns.") }
            try transaction {
                let old = try rootsReport()
                for root in old where !roots.contains(root.path) {
                    try removeEntries(root: root.path)
                    try run("DELETE FROM roots WHERE path=?", [root.path])
                }
                for root in roots { try run("INSERT OR IGNORE INTO roots(path) VALUES(?)", [root]) }
                try run("INSERT INTO configuration(key,value) VALUES('preferences',?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", [String(decoding: try JSONEncoder().encode(preferences), as: UTF8.self)])
            }
        }
    }
    public func rootsReport() throws -> [SearchRoot] {
        try synchronized {
            let s = try statement("SELECT path,indexed,count,issue,available FROM roots ORDER BY path"); defer { sqlite3_finalize(s) }
            var result: [SearchRoot] = []
            while true {
                let rc = sqlite3_step(s); if rc == SQLITE_DONE { return result }; guard rc == SQLITE_ROW else { throw SearchFailure(errorText()) }
                result.append(SearchRoot(path: text(s, 0), indexedAt: sqlite3_column_double(s, 1), count: Int(sqlite3_column_int64(s, 2)),
                                         issue: sqlite3_column_type(s, 3) == SQLITE_NULL ? nil : text(s, 3), available: sqlite3_column_int(s, 4) != 0))
            }
        }
    }
    public func markRoot(_ root: String, count: Int, issue: String?, available: Bool, completed: Bool) throws {
        let root = SearchPaths.canonical(root)
        try synchronized {
            let s = try statement("SELECT count(*) FROM entries WHERE root=?", [root]); defer { sqlite3_finalize(s) }
            guard sqlite3_step(s) == SQLITE_ROW else { throw SearchFailure(errorText()) }
            let indexedCount = sqlite3_column_int64(s, 0)
            try run("INSERT INTO roots(path,count,issue,available,indexed) VALUES(?,?,?,?,?) ON CONFLICT(path) DO UPDATE SET count=excluded.count,issue=excluded.issue,available=excluded.available,indexed=CASE WHEN ?='1' THEN excluded.indexed ELSE roots.indexed END",
                    [root, String(indexedCount), issue, available ? "1" : "0", String(completed ? Date().timeIntervalSince1970 : 0), completed ? "1" : "0"])
        }
    }
    /// Rows whose content did not change are only noted as seen, without writing to the index.
    public func upsert(_ items: [SearchItem], root: String, generation: String) throws {
        let root = SearchPaths.canonical(root)
        try synchronized { try transaction {
            for item in items {
                let path = SearchPaths.entry(item.path)
                let alternate = item.alternateNames.isEmpty ? "[]" : String(decoding: try JSONEncoder().encode(item.alternateNames), as: UTF8.self)
                var entry: Int64?, sameItem = false, sameKind = false, oldKeys: [String] = []
                let old = try statement("SELECT rowid,root,name,kind,alternate,modified,name_key,words,grams FROM entries WHERE path=?", [path])
                if sqlite3_step(old) == SQLITE_ROW {
                    entry = sqlite3_column_int64(old, 0)
                    sameKind = text(old, 3) == item.kind.rawValue
                    sameItem = sameKind && text(old, 1) == root && text(old, 2) == item.name && text(old, 4) == alternate
                        && abs(sqlite3_column_double(old, 5) - item.modified) < 0.001
                    if !sameItem || !keysCurrent { oldKeys = [text(old, 6), text(old, 7), text(old, 8)] }
                }
                sqlite3_finalize(old)
                if let entry, sameItem, keysCurrent { try markSeen(entry, generation); continue }
                let key = SearchText.normalized(item.name), latin = SearchText.latin(item.name)
                let words = SearchText.normalized(item.name + " " + item.path) + (latin == key ? "" : " " + latin)
                let grams = SearchText.grams(item.name) + (latin == key ? "" : " " + SearchText.grams(latin))
                let sameKeys = oldKeys == [key, words, grams]
                if let entry, sameItem, sameKeys { try markSeen(entry, generation); continue }
                try run("INSERT INTO entries(path,root,name,kind,alternate,modified,name_key,words,grams,seen) VALUES(?,?,?,?,?,?,?,?,?,?) ON CONFLICT(path) DO UPDATE SET root=excluded.root,name=excluded.name,kind=excluded.kind,alternate=excluded.alternate,modified=excluded.modified,name_key=excluded.name_key,words=excluded.words,grams=excluded.grams,seen=excluded.seen",
                        [path, root, item.name, item.kind.rawValue, alternate, String(item.modified), key, words, grams, generation])
                let id = entry ?? sqlite3_last_insert_rowid(db)
                if !sameKeys || !sameKind {
                    try run("DELETE FROM filenames WHERE rowid=?", [String(id)])
                    if item.kind != .application { try run("INSERT INTO filenames(rowid,path,words,grams) SELECT rowid,path,words,grams FROM entries WHERE path=?", [path]) }
                }
                try markSeen(id, generation)
            }
        } }
    }
    private func markSeen(_ entry: Int64, _ generation: String) throws {
        try run("INSERT OR IGNORE INTO temp.scan_seen(generation,entry) VALUES(?,?)", [generation, String(entry)])
    }
    private func subtree(_ path: String) -> (sql: String, bindings: [String?]) {
        let prefix = SearchPaths.childrenPrefix(path)
        return ("(path=? OR (path>=? AND path<?))", [path, prefix, prefix + "\u{10ffff}"])
    }
    /// What could not be read may still exist, so its rows count as seen.
    private func keep(_ unreadable: [String], root: String, generation: String) throws {
        for path in unreadable {
            let range = subtree(path)
            try run("INSERT OR IGNORE INTO temp.scan_seen(generation,entry) SELECT ?,rowid FROM entries WHERE root=? AND \(range.sql)", [generation, root] + range.bindings)
        }
    }
    private func removeEntries(root: String, unseen: String? = nil, scope: String? = nil) throws {
        var whereClause = "root=?" + (unseen == nil ? "" : " AND NOT EXISTS (SELECT 1 FROM temp.scan_seen s WHERE s.generation=? AND s.entry=entries.rowid)")
        var bindings: [String?] = [root] + (unseen.map { [$0] } ?? [])
        if let scope {
            let range = subtree(scope)
            whereClause += " AND " + range.sql; bindings += range.bindings
        }
        try run("DELETE FROM filenames WHERE rowid IN (SELECT rowid FROM entries WHERE \(whereClause))", bindings)
        try run("DELETE FROM entries WHERE \(whereClause)", bindings)
    }
    /// A failed/cancelled scan never deletes unseen entries. Reconcile deletion only with complete coverage,
    /// apart from `unreadable` paths, whose entries are kept.
    public func finishScan(root: String, generation: String, complete: Bool, scope: String? = nil, unreadable: [String] = []) throws {
        try synchronized { try transaction {
            if complete {
                let root = SearchPaths.canonical(root)
                try keep(unreadable, root: root, generation: generation)
                try removeEntries(root: root, unseen: generation, scope: scope.map(SearchPaths.canonical))
            }
            try run("DELETE FROM temp.scan_seen WHERE generation=?", [generation])
        } }
    }
    /// Reconciles the direct children of one folder. Child folders outside `descended` were not read, so
    /// their contents stay as they are.
    func finishListing(of folder: String, root: String, generation: String, descended: Set<String>, unreadable: [String]) throws {
        try synchronized { try transaction {
            if !unreadable.contains(where: { SearchPaths.isWithin(folder, root: $0) }) {
                try keep(unreadable, root: root, generation: generation)
                for child in try indexedChildren(of: folder) {
                    let s = try statement("SELECT kind FROM entries WHERE path=? AND EXISTS (SELECT 1 FROM temp.scan_seen s WHERE s.generation=? AND s.entry=entries.rowid)", [child, generation])
                    let kind = sqlite3_step(s) == SQLITE_ROW ? text(s, 0) : nil
                    sqlite3_finalize(s)
                    if kind == nil { try removeEntries(root: root, scope: child) }
                    else if kind != SearchItemKind.folder.rawValue || descended.contains(child) { try removeEntries(root: root, unseen: generation, scope: child) }
                }
            }
            try run("DELETE FROM temp.scan_seen WHERE generation=?", [generation])
        } }
    }
    /// Steps over each child's subtree in the path index instead of reading it. May name a child twice.
    private func indexedChildren(of folder: String) throws -> [String] {
        let prefix = SearchPaths.childrenPrefix(folder)
        var children: [String] = [], position = prefix
        while true {
            let s = try statement("SELECT path FROM entries WHERE path>? AND path<? ORDER BY path LIMIT 1", [position, prefix + "\u{10ffff}"])
            let rc = sqlite3_step(s), path = rc == SQLITE_ROW ? text(s, 0) : ""
            sqlite3_finalize(s)
            if rc == SQLITE_DONE { return children }
            guard rc == SQLITE_ROW else { throw SearchFailure(errorText()) }
            let rest = path.utf8.dropFirst(prefix.utf8.count)
            if let slash = rest.firstIndex(of: UInt8(ascii: "/")) {
                let child = String(path[..<slash])
                children.append(child); position = child + "/\u{10ffff}"
            } else { children.append(path); position = path }
        }
    }
    func containsFolder(_ path: String) throws -> Bool {
        try synchronized {
            let s = try statement("SELECT 1 FROM entries WHERE path=? AND kind='folder'", [path]); defer { sqlite3_finalize(s) }
            return sqlite3_step(s) == SQLITE_ROW
        }
    }
    public func replaceApplications(_ items: [SearchItem], complete: Bool, unreadable: [String] = []) throws {
        let generation = UUID().uuidString
        try upsert(items, root: "@applications", generation: generation)
        try finishScan(root: "@applications", generation: generation, complete: complete, unreadable: unreadable)
        try synchronized {
            try run("INSERT INTO configuration(key,value) VALUES('applicationsComplete',?) ON CONFLICT(key) DO UPDATE SET value=excluded.value WHERE value!=excluded.value", [complete ? "1" : "0"])
        }
    }
    public func setAlias(_ alias: String?, for path: String) throws {
        let alias = alias?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (alias?.count ?? 0) <= 80 else { throw SearchFailure("Use an alias of at most 80 characters.") }
        try synchronized { try run("INSERT INTO item_preferences(path,alias) VALUES(?,?) ON CONFLICT(path) DO UPDATE SET alias=excluded.alias", [path, alias?.isEmpty == true ? nil : alias]) }
    }
    public func setFavorite(_ favorite: Bool, for path: String) throws {
        try synchronized { try run("INSERT INTO item_preferences(path,favorite) VALUES(?,?) ON CONFLICT(path) DO UPDATE SET favorite=excluded.favorite", [path, favorite ? "1" : "0"]) }
    }
    public func recordOpen(_ path: String) throws {
        try synchronized { try run("INSERT INTO item_preferences(path,visits,opened) VALUES(?,1,?) ON CONFLICT(path) DO UPDATE SET visits=min(100000,item_preferences.visits+1),opened=excluded.opened", [path, String(Date().timeIntervalSince1970)]) }
    }
    public func clearHistory() throws { try synchronized { try run("UPDATE item_preferences SET visits=0,opened=0") } }
    public func query(_ query: String, limit: Int = 50, scope: SearchScope = .all, cancellation: SearchCancellation? = nil) throws -> SearchResponse {
        guard !query.contains("\0"), (1...200).contains(limit) else { throw SearchFailure("Use a query of at most 256 characters and a limit from 1 to 200.") }
        if let path = SearchDirectPath.path(from: query) {
            if cancellation?.isCancelled == true { throw CancellationError() }
            var items: [SearchItem] = []
            if var item = SearchDirectPath.item(at: path) {
                try synchronized {
                    let s = try statement("SELECT alias,favorite,visits,opened FROM item_preferences WHERE path=?", [item.path])
                    defer { sqlite3_finalize(s) }
                    if sqlite3_step(s) == SQLITE_ROW {
                        item.alias = sqlite3_column_type(s, 0) == SQLITE_NULL ? nil : text(s, 0)
                        item.favorite = sqlite3_column_int(s, 1) != 0
                        item.visits = Int(sqlite3_column_int64(s, 2)); item.lastOpened = sqlite3_column_double(s, 3)
                    }
                }
                items = [item]
            }
            return SearchResponse(query: query, items: items)
        }
        guard query.count <= 256 else { throw SearchFailure("Use a query of at most 256 characters and a limit from 1 to 200.") }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let browsing = q.isEmpty && scope != .all
        var response = try synchronized {
            let roots = scope == .applications ? [] : try rootsReport()
            let context = cancellation.map { Unmanaged.passRetained($0).toOpaque() }
            if let context {
                sqlite3_progress_handler(db, 1000, { pointer in
                    guard let pointer else { return 0 }
                    return Unmanaged<SearchCancellation>.fromOpaque(pointer).takeUnretainedValue().isCancelled ? 1 : 0
                }, context)
            }
            defer {
                if let context { sqlite3_progress_handler(db, 0, nil, nil); Unmanaged<SearchCancellation>.fromOpaque(context).release() }
            }
            let state = try statement("SELECT value FROM configuration WHERE key='applicationsComplete'")
            let applicationsComplete = sqlite3_step(state) == SQLITE_ROW && text(state, 0) == "1"
            sqlite3_finalize(state)
            let columns = "e.path,e.name,e.kind,e.alternate,e.modified,p.alias,coalesce(p.favorite,0),coalesce(p.visits,0),coalesce(p.opened,0)"
            let join = " LEFT JOIN item_preferences p ON p.path=e.path LEFT JOIN roots r ON r.path=e.root "
            let visible = "WHERE (e.root='@applications' OR r.available=1)" + (scope.predicate.map { " AND " + $0 } ?? "")
            var sql: String
            var bindings: [String?] = []
            if browsing {
                sql = "SELECT \(columns) FROM entries e\(join)\(visible)"
                // The requested subset is ordered by SQLite before its display limit. Empty file
                // and folder scopes can therefore browse even items that have never been opened.
                sql += " ORDER BY " + scope.browseOrder + " LIMIT \(limit + 1)"
            } else {
                // Collect candidates from an index each. An OR across these tables reads every entry,
                // and CROSS JOIN fixes the order so the planner cannot return to that.
                var candidates = "SELECT rowid AS id FROM entries WHERE kind='application' UNION SELECT a.rowid FROM item_preferences q CROSS JOIN entries a ON a.path=q.path WHERE "
                if let expression = SearchText.matchExpression(q) {
                    candidates += "q.alias IS NOT NULL UNION SELECT rowid FROM filenames WHERE filenames MATCH ?"
                    bindings.append(expression)
                } else { candidates += "q.favorite=1 OR q.visits>0" }
                sql = "SELECT \(columns) FROM (\(candidates)) c CROSS JOIN entries e ON e.rowid=c.id\(join)\(visible)"
                sql += " ORDER BY CASE WHEN p.alias=? COLLATE NOCASE THEN 0 WHEN e.name_key=? THEN 1 WHEN e.name_key>=? AND e.name_key<? THEN 2 WHEN p.alias IS NOT NULL THEN 3 WHEN e.kind='application' THEN 4 ELSE 5 END,p.favorite DESC,p.opened DESC,e.modified DESC,e.path LIMIT 20001"
                let key = SearchText.normalized(q); bindings += [key, key, key, key + "\u{10ffff}"]
            }
            let s = try statement(sql, bindings); defer { sqlite3_finalize(s) }
            var items: [SearchItem] = [], truncated = false
            while true {
                if cancellation?.isCancelled == true { throw CancellationError() }
                let rc = sqlite3_step(s); if rc == SQLITE_DONE { break }
                if rc == SQLITE_INTERRUPT, cancellation?.isCancelled == true { throw CancellationError() }
                guard rc == SQLITE_ROW else { throw SearchFailure(errorText()) }
                if items.count == 20000 { truncated = true; break }
                let alternate = (try? JSONDecoder().decode([String].self, from: Data(text(s, 3).utf8))) ?? []
                items.append(SearchItem(path: text(s, 0), name: text(s, 1), kind: SearchItemKind(rawValue: text(s, 2)) ?? .file,
                                        alternateNames: alternate, modified: sqlite3_column_double(s, 4), alias: sqlite3_column_type(s, 5) == SQLITE_NULL ? nil : text(s, 5),
                                        favorite: sqlite3_column_int(s, 6) != 0, visits: Int(sqlite3_column_int64(s, 7)), lastOpened: sqlite3_column_double(s, 8)))
            }
            var issues = roots.compactMap(\.issue)
            let needsApplications = scope != .files && scope != .folders
            let applicationsReady = !needsApplications || applicationsComplete
            if !applicationsReady { issues.append("Applications are not fully indexed. Refresh the search index.") }
            if truncated { issues.append("There are more matching files. Refine your search.") }
            return SearchResponse(query: query, items: items, roots: roots,
                                  complete: applicationsReady && !truncated && roots.allSatisfy { $0.available && $0.indexedAt > 0 && $0.issue == nil }, issues: issues, limited: truncated)
        }
        let ranked = browsing ? response.items : SearchRanking.sorted(response.items, query: q, limit: limit + 1, cancellation: cancellation)
        response.hasMoreResults = ranked.count > limit ? true : nil
        response.items = Array(ranked.prefix(limit))
        if cancellation?.isCancelled == true { throw CancellationError() }
        return response
    }
}
