import XCTest
@testable import SearchCore

final class SearchCoreTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("thermo-search-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return URL(fileURLWithPath: SearchPaths.canonical(url.path))
    }
    func testExplicitIntentWinsOverUsageAndAliasesPersist() throws {
        let dir = try directory(), store = try SearchStore(directory: dir)
        let calculator = SearchItem(path: "/Applications/Calculator.app", name: "Calculator", kind: .application)
        let calendar = SearchItem(path: "/Applications/Calendar.app", name: "Calendar", kind: .application)
        try store.replaceApplications([calculator, calendar], complete: true)
        for _ in 0..<10 { try store.recordOpen(calendar.path) }
        XCTAssertEqual(try store.query("Calculator").items.first?.path, calculator.path)
        try store.setAlias("calc", for: calculator.path)
        XCTAssertEqual(try store.query("calc").items.first?.path, calculator.path)
        let reopened = try SearchStore(directory: dir)
        XCTAssertEqual(try reopened.query("calc").items.first?.alias, "calc")
        try reopened.clearHistory()
        XCTAssertEqual(try reopened.query("Calendar").items.first?.visits, 0)
        for _ in 0..<10 { try reopened.recordOpen(calculator.path) }
        XCTAssertEqual(try reopened.query("Cal").items.first?.path, calculator.path)
    }
    func testExactNameAndAliasBeatFrequentlyUsedPrefixAndInitials() {
        let now = Date().timeIntervalSince1970
        let exact = SearchItem(path: "/gc", name: "GC", kind: .file)
        let alias = SearchItem(path: "/alias", name: "build tool", kind: .file, alias: "gc")
        let initials = SearchItem(path: "/chrome", name: "Google Chrome", kind: .application, visits: 100, lastOpened: now)
        let prefix = SearchItem(path: "/gc-tool", name: "GC Tools", kind: .file, visits: 100, lastOpened: now)
        for items in [[initials, prefix, exact, alias], [alias, exact, prefix, initials]] {
            XCTAssertEqual(SearchRanking.sorted(items, query: "  GC  ").map(\.path), [alias.path, exact.path, initials.path, prefix.path])
        }
    }
    func testFileIndexFindsSubsequencesTyposAndCJKWithoutSpotlight() throws {
        let dir = try directory(), store = try SearchStore(directory: dir.appendingPathComponent("db"))
        var prefs = SearchPreferences(); prefs.roots = [dir.path]; try store.savePreferences(prefs)
        let items = [SearchItem(path: dir.path + "/Quarterly Report.pdf", name: "Quarterly Report.pdf", kind: .file),
                     SearchItem(path: dir.path + "/budget.txt", name: "budget.txt", kind: .file),
                     SearchItem(path: dir.path + "/项目说明书.pdf", name: "项目说明书.pdf", kind: .file)]
        try store.upsert(items, root: dir.path, generation: "one")
        try store.markRoot(dir.path, count: 3, issue: nil, available: true, completed: true)
        XCTAssertEqual(try store.query("qrp").items.first?.name, "Quarterly Report.pdf")
        XCTAssertEqual(try store.query("budegt").items.first?.name, "budget.txt")
        XCTAssertEqual(try store.query("说明").items.first?.name, "项目说明书.pdf")
        XCTAssertEqual(try store.query("shuoming").items.first?.name, "项目说明书.pdf")
        XCTAssertTrue(try store.query("no-such-file").items.isEmpty)
        XCTAssertTrue(try store.query("\" OR *").items.isEmpty)
        XCTAssertThrowsError(try store.query("a\0b"))
    }
    func testIncompleteScanCannotRemoveUnseenFilesAndScopeDeletionIsBounded() throws {
        let dir = try directory(), store = try SearchStore(directory: dir.appendingPathComponent("db"))
        var prefs = SearchPreferences(); prefs.roots = [dir.path]; try store.savePreferences(prefs)
        let a = SearchItem(path: dir.path + "/a/report.txt", name: "report.txt", kind: .file)
        let b = SearchItem(path: dir.path + "/ab/report.txt", name: "report.txt", kind: .file)
        try store.upsert([a, b], root: dir.path, generation: "old")
        try store.finishScan(root: dir.path, generation: "new", complete: false)
        XCTAssertEqual(try store.query("report").items.count, 2)
        try store.finishScan(root: dir.path, generation: "new", complete: true, scope: dir.path + "/a")
        XCTAssertEqual(try store.query("report").items.map(\.path), [b.path])
        try store.markRoot(dir.path, count: 1, issue: "Offline", available: false, completed: false)
        let response = try store.query("report")
        XCTAssertTrue(response.items.isEmpty); XCTAssertFalse(response.complete); XCTAssertTrue(response.issues.contains("Offline"))
    }
    func testScannerRespectsInheritedIgnoreRulesAndDoesNotFollowSymlinks() throws {
        let root = try directory(), outside = try directory()
        try FileManager.default.createDirectory(at: root.appendingPathComponent("nested"), withIntermediateDirectories: true)
        for file in ["keep.txt", "drop.tmp", "nested/visible.txt", "nested/secret.log"] { try Data().write(to: root.appendingPathComponent(file)) }
        try Data("*.log\n*.tmp\n!drop.tmp\n".utf8).write(to: root.appendingPathComponent(".gitignore"))
        try Data().write(to: outside.appendingPathComponent("outside.txt"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("linked"), withDestinationURL: outside)
        var items: [SearchItem] = []
        let response = try SearchFileScanner.scan(root: root, preferences: SearchPreferences(), cancellation: SearchCancellation()) { items += $0 }
        XCTAssertTrue(response.complete)
        XCTAssertTrue(items.contains { $0.name == "drop.tmp" })
        XCTAssertFalse(items.contains { $0.name == "secret.log" || $0.name == "outside.txt" })
        items = []
        _ = try SearchFileScanner.scan(root: root, scope: root.appendingPathComponent("nested"), preferences: SearchPreferences(), cancellation: SearchCancellation()) { items += $0 }
        XCTAssertEqual(items.map(\.name), ["visible.txt"])
    }
    func testApplicationCatalogIncludesLocalizedMetadataWithoutSizing() throws {
        let root = try directory(), bundle = root.appendingPathComponent("工具.app")
        try FileManager.default.createDirectory(at: bundle.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        let info = ["CFBundleIdentifier": "test.thermo.search", "CFBundleName": "Tools", "CFBundleDisplayName": "工具箱", "CFBundleExecutable": "toolbox"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        let report = ApplicationCatalog.scan(roots: [root])
        XCTAssertTrue(report.complete); XCTAssertEqual(report.items.first?.name, "工具箱")
        XCTAssertEqual(SearchRanking.sorted(report.items, query: "toolbox").first?.path, bundle.path)
        XCTAssertEqual(SearchRanking.sorted(report.items, query: "工具").count, 1)
    }
    func testApplicationScanKeepsFoldersNextToPackagesAndStopsAtTheDepthLimit() throws {
        let root = try directory()
        func app(_ relative: String) throws {
            let contents = root.appendingPathComponent(relative).appendingPathComponent("Contents")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            let name = (relative as NSString).lastPathComponent.replacingOccurrences(of: ".app", with: "")
            try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "test." + name, "CFBundleName": name], format: .xml, options: 0)
                .write(to: contents.appendingPathComponent("Info.plist"))
        }
        for i in 0..<10 {
            try app("A\(i).app"); try app("Folder\(i)/Inner\(i).app")
            try Data().write(to: root.appendingPathComponent("tool\(i)"))
        }
        try app("B.bundle/Hidden.app")
        try app("1/2/3/4/5/Deep.app")            // depth 6: kept (Unity Hub editors live here)
        try app("1/2/3/4/5/6/7/Template.app")    // deeper: build templates, not launchable apps
        let names = Set(ApplicationCatalog.scan(roots: [root]).items.map(\.name))
        XCTAssertTrue(names.isSuperset(of: Set((0..<10).flatMap { ["A\($0)", "Inner\($0)"] } + ["Deep"])), "\(names.sorted())")
        XCTAssertFalse(names.contains("Template"))
        XCTAssertFalse(names.contains("Hidden"))
    }
    func testApplicationScanOfTheRealSystemKeepsNestedCoreServicesApps() {
        // A stray skipDescendants() on a package or file once made the enumerator skip the next
        // folder on the sealed system volume, dropping CoreServices/RemoteManagement's apps.
        let agent = "/System/Library/CoreServices/RemoteManagement/ARDAgent.app"
        guard FileManager.default.fileExists(atPath: agent) else { return }
        let paths = ApplicationCatalog.scan(roots: [URL(fileURLWithPath: "/System/Library/CoreServices")]).items.map(\.path)
        XCTAssertTrue(paths.contains(agent))
    }
    func testWordInitialsIncludingPinyinRankAboveLooseLetterMatches() {
        let settings = SearchItem(path: "/System/Applications/System Settings.app", name: "系统设置", kind: .application)
        let info = SearchItem(path: "/System/Applications/Utilities/System Information.app", name: "系统信息", kind: .application)
        let rex = SearchItem(path: "/Applications/Rex Beta.app", name: "Rex Beta", kind: .application)
        let chrome = SearchItem(path: "/Applications/Google Chrome.app", name: "Google Chrome", kind: .application)
        XCTAssertEqual(SearchText.initials("系统设置"), "xtsz")
        XCTAssertEqual(SearchText.initials("Google Chrome"), "gc")
        XCTAssertEqual(SearchRanking.sorted([rex, settings, info], query: "xt").last?.name, "Rex Beta")
        XCTAssertEqual(SearchRanking.sorted([rex, info, settings], query: "xtsz").first?.name, "系统设置")
        XCTAssertEqual(SearchRanking.sorted([rex, chrome], query: "gc").first?.name, "Google Chrome")
        // A typed name still beats initials.
        let gc = SearchItem(path: "/Applications/GC.app", name: "GC", kind: .application)
        XCTAssertEqual(SearchRanking.sorted([chrome, gc], query: "gc").first?.name, "GC")
    }
    func testRecentUseLiftsALooserMatchButNeverAboveAnExactName() {
        let now = Date().timeIntervalSince1970
        let settings = SearchItem(path: "/System/Applications/System Settings.app", name: "系统设置", kind: .application, visits: 10, lastOpened: now)
        let assistant = SearchItem(path: "/System/Library/CoreServices/Setup Assistant.app", name: "设置助理", kind: .application)
        XCTAssertEqual(SearchRanking.sorted([assistant, settings], query: "设置").map(\.name), ["系统设置", "设置助理"])
        // Unused: the prefix match still wins.
        let unused = SearchItem(path: settings.path, name: "系统设置", kind: .application)
        XCTAssertEqual(SearchRanking.sorted([unused, assistant], query: "设置").map(\.name), ["设置助理", "系统设置"])
        // An exact name beats any amount of use elsewhere.
        let exact = SearchItem(path: "/Applications/设置.app", name: "设置", kind: .application)
        XCTAssertEqual(SearchRanking.sorted([settings, exact], query: "设置").first?.name, "设置")
    }
    func testApplicationCatalogReadsLocalizedNamesForThePreferredLanguagesNotTheProcess() throws {
        let root = try directory()
        func app(_ name: String, info: [String: String]) throws -> URL {
            let bundle = root.appendingPathComponent(name + ".app"), resources = bundle.appendingPathComponent("Contents/Resources")
            try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: bundle.appendingPathComponent("Contents/Info.plist"))
            return bundle
        }
        // System apps since macOS 13: every language in one InfoPlist.loctable.
        let calculator = try app("Calculator", info: ["CFBundleIdentifier": "test.calc", "CFBundleName": "Calculator", "CFBundleDevelopmentRegion": "en"])
        let table: [String: [String: String]] = ["en": ["CFBundleDisplayName": "Calculator"], "zh_CN": ["CFBundleDisplayName": "计算器", "CFBundleName": "计算器"],
                                                 "zh_TW": ["CFBundleDisplayName": "計算機"], "ja": ["CFBundleDisplayName": "計算機"]]
        try PropertyListSerialization.data(fromPropertyList: table, format: .binary, options: 0).write(to: calculator.appendingPathComponent("Contents/Resources/InfoPlist.loctable"))
        // Third-party apps: classic per-language strings files.
        let terminal = try app("Terminal", info: ["CFBundleIdentifier": "test.term", "CFBundleName": "Terminal", "CFBundleDevelopmentRegion": "en"])
        let zh = terminal.appendingPathComponent("Contents/Resources/zh-Hans.lproj")
        try FileManager.default.createDirectory(at: zh, withIntermediateDirectories: true)
        try Data("\"CFBundleDisplayName\" = \"终端\";\n".utf8).write(to: zh.appendingPathComponent("InfoPlist.strings"))

        let zhUser = ["zh-Hans-JP", "en-JP", "zh-Hant-HK"]
        let calc = try XCTUnwrap(ApplicationCatalog.item(at: calculator, languages: zhUser))
        XCTAssertEqual(calc.name, "计算器")
        XCTAssertTrue(calc.alternateNames.contains("计算器") && calc.alternateNames.contains("計算機") && calc.alternateNames.contains("Calculator"))
        XCTAssertEqual(SearchRanking.sorted([calc], query: "jsq").first?.path, calc.path)
        let term = try XCTUnwrap(ApplicationCatalog.item(at: terminal, languages: zhUser))
        XCTAssertEqual(term.name, "终端")
        XCTAssertEqual(SearchRanking.sorted([term], query: "终端").first?.path, term.path)
        // An English-only user keeps English names and is not matched by unrelated languages.
        let english = try XCTUnwrap(ApplicationCatalog.item(at: calculator, languages: ["en-US"]))
        XCTAssertEqual(english.name, "Calculator")
        XCTAssertFalse(english.alternateNames.contains("计算器"))
    }
    func testApplicationCatalogFindsDeepGroupsWithoutIndexingPackageInternalsOrDirectoryLinks() throws {
        let root = try directory(), outside = try directory()
        func app(_ relative: String, in base: URL) throws -> URL {
            let url = base.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: url.appendingPathComponent("Contents"), withIntermediateDirectories: true)
            let info = ["CFBundleIdentifier": "test." + url.lastPathComponent, "CFBundleName": url.deletingPathExtension().lastPathComponent]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: url.appendingPathComponent("Contents/Info.plist"))
            return url
        }
        let nested = try app("Vendor/Tools/Utilities/Deep.app", in: root)
        let outer = try app("Outer.app", in: root)
        _ = try app("Outer.app/Contents/Helpers/Private.app", in: root)
        _ = try app("Archive.bundle/Contents/Private.app", in: root)
        _ = try app("Outside.app", in: outside)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("linked-folder"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Vendor/loop"), withDestinationURL: root)
        let report = ApplicationCatalog.scan(roots: [root, root.appendingPathComponent("Vendor")])
        XCTAssertTrue(report.complete, report.issues.joined(separator: "; "))
        XCTAssertEqual(Set(report.items.map(\.path)), Set([nested.path, outer.path]))
        XCTAssertEqual(report.items.count, 2)
        let store = try SearchStore(directory: root.appendingPathComponent("index"))
        try store.replaceApplications(report.items, complete: report.complete)
        XCTAssertEqual(try store.query("Deep").items.first?.path, nested.path)
        let token = SearchCancellation(); token.cancel()
        XCTAssertFalse(ApplicationCatalog.scan(roots: [root], cancellation: token).complete)
    }
    func testDefaultApplicationCatalogFindsFinderAndSystemUtilities() throws {
        let report = ApplicationCatalog.scan()
        let store = try SearchStore(directory: directory())
        try store.replaceApplications(report.items, complete: report.complete)
        for (query, path) in [
            ("finder", "/System/Library/CoreServices/Finder.app"),
            ("Screen Sharing", "/System/Library/CoreServices/Applications/Screen Sharing.app"),
            ("Terminal", "/System/Applications/Utilities/Terminal.app"),
            ("Activity Monitor", "/System/Applications/Utilities/Activity Monitor.app")
        ] where FileManager.default.fileExists(atPath: path) {
            XCTAssertEqual(try store.query(query).items.first?.path, path, query)
        }
    }
    func testCancelledQueryAndOverlappingRootsAreRejected() throws {
        let dir = try directory(), store = try SearchStore(directory: dir.appendingPathComponent("db"))
        var prefs = SearchPreferences(); prefs.roots = [dir.path, dir.appendingPathComponent("nested").path]
        XCTAssertThrowsError(try store.savePreferences(prefs))
        let token = SearchCancellation(); token.cancel()
        XCTAssertThrowsError(try store.query("abc", cancellation: token))
        prefs.roots = ["/", dir.path]
        XCTAssertThrowsError(try store.savePreferences(prefs))
        XCTAssertTrue(SearchPaths.isWithin("/Users/name", root: "/"))
        XCTAssertFalse(SearchPaths.isWithin("/ab/file", root: "/a"))
    }
    func testIgnoreCharacterClassesTrailingSpacesAndRootBoundary() throws {
        let rule = try XCTUnwrap(SearchIgnoreRule("[Bb]uild/   ", base: "/project"))
        XCTAssertTrue(rule.matches("/project/nested/Build", directory: true))
        XCTAssertFalse(rule.matches("/project/nested/Build", directory: false))
        let literalSpace = try XCTUnwrap(SearchIgnoreRule("notes\\ ", base: "/project"))
        XCTAssertTrue(literalSpace.matches("/project/notes ", directory: false))
        XCTAssertFalse(literalSpace.matches("/project/notes", directory: false))
        let root = try XCTUnwrap(SearchIgnoreRule("*.tmp", base: "/"))
        XCTAssertTrue(root.matches("/Users/name/file.tmp", directory: false))
    }
    func testCustomApplicationPackageIsSearchableButHiddenWhenItsVolumeIsUnavailable() throws {
        let root = try directory(), bundle = root.appendingPathComponent("Portable.app")
        try FileManager.default.createDirectory(at: bundle.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        let info = ["CFBundleIdentifier": "test.thermo.portable", "CFBundleName": "Portable Tools", "CFBundleExecutable": "portable"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        let store = try SearchStore(directory: root.appendingPathComponent("index"))
        var prefs = SearchPreferences(); prefs.roots = [root.path]; try store.savePreferences(prefs)
        var items: [SearchItem] = []
        let report = try SearchFileScanner.scan(root: root, preferences: prefs, cancellation: SearchCancellation(), excludingPaths: [store.directory.path]) { items += $0 }
        XCTAssertTrue(report.complete)
        XCTAssertEqual(items.count, 1); XCTAssertEqual(items.first?.kind, .application)
        try store.upsert(items, root: root.path, generation: "one")
        try store.markRoot(root.path, count: report.count, issue: nil, available: true, completed: true)
        XCTAssertEqual(try store.query("Portable Tools").items.first?.path, bundle.path)
        try store.markRoot(root.path, count: 1, issue: "Offline", available: false, completed: false)
        XCTAssertTrue(try store.query("Portable Tools").items.isEmpty)
    }
}
