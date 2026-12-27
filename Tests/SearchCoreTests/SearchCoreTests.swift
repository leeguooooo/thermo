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
    func testUnusedSystemHelpersSitBelowRealAppsUntilOpenedOrNamedExactly() {
        let core = "/System/Library/CoreServices/"
        var trap = SearchItem(path: core + "ThermalTrap.app", name: "ThermalTrap", kind: .application)
        let weather = SearchItem(path: "/System/Applications/Weather.app", name: "天气", kind: .application, alternateNames: ["Weather"])
        XCTAssertEqual(SearchRanking.sorted([trap, weather], query: "th").map(\.name), ["天气", "ThermalTrap"])
        XCTAssertEqual(SearchRanking.sorted([weather, trap], query: "thermaltrap").first?.name, "ThermalTrap")
        trap.visits = 1; trap.lastOpened = Date().timeIntervalSince1970
        XCTAssertEqual(SearchRanking.sorted([weather, trap], query: "th").first?.name, "ThermalTrap")
        // Finder lives in the same folder and is a real app.
        let finder = SearchItem(path: core + "Finder.app", name: "Finder", kind: .application)
        let final = SearchItem(path: "/Applications/Affinity.app", name: "Affinity", kind: .application)
        XCTAssertEqual(SearchRanking.sorted([final, finder], query: "fin").first?.name, "Finder")
    }
    func testRecentUseLiftsALooserMatchButNeverAboveAnExactName() {
        let now = Date().timeIntervalSince1970
        let settings = SearchItem(path: "/System/Applications/System Settings.app", name: "系统设置", kind: .application, visits: 10, lastOpened: now)
        let assistant = SearchItem(path: "/System/Library/CoreServices/Setup Assistant.app", name: "设置助理", kind: .application)
        XCTAssertEqual(SearchRanking.sorted([assistant, settings], query: "设置").map(\.name), ["系统设置", "设置助理"])
        // Unused: the prefix match still wins between ordinary apps.
        let unused = SearchItem(path: settings.path, name: "系统设置", kind: .application)
        let helper = SearchItem(path: "/Applications/Setup Helper.app", name: "设置助理", kind: .application)
        XCTAssertEqual(SearchRanking.sorted([unused, helper], query: "设置").map(\.name), ["设置助理", "系统设置"])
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
    func testPinyinWithoutSpacesRanksTheAppAboveNamesStartingWithIt() throws {
        let store = try SearchStore(directory: directory())
        let wechat = SearchItem(path: "/Applications/WeChat.app", name: "微信", kind: .application)
        let notes = SearchItem(path: "/sample/weixin-notes.txt", name: "weixin-notes.txt", kind: .file)
        try store.replaceApplications([wechat], complete: true)
        try store.upsert([notes], root: "/sample", generation: "one")
        try store.markRoot("/sample", count: 1, issue: nil, available: true, completed: true)
        XCTAssertEqual(try store.query("weixin").items.map(\.path), [wechat.path, notes.path])
        let exact = SearchItem(path: "/sample/weixin", name: "weixin", kind: .file)
        XCTAssertEqual(SearchRanking.sorted([notes, wechat, exact], query: "weixin").map(\.path), [exact.path, wechat.path, notes.path])
        // The Chinese name may only be an alternate, on an English system.
        let english = SearchItem(path: wechat.path, name: "WeChat", kind: .application, alternateNames: ["微信"])
        XCTAssertEqual(SearchRanking.sorted([notes, english], query: "weixin").first?.path, wechat.path)
    }
    func testCommonPolyphonicWordsUseTheirReadingInRankingAndTheIndex() throws {
        XCTAssertEqual(SearchText.latin("QQ音乐"), "qq yin yue")
        XCTAssertEqual(SearchText.latin("音乐.mp3"), "yin yue.mp3")
        XCTAssertEqual(SearchText.initials("重庆银行"), "cqyh")
        let store = try SearchStore(directory: directory())
        let items = ["音乐", "银行流水", "重庆"].map { SearchItem(path: "/sample/" + $0, name: $0, kind: .folder) }
        try store.upsert(items, root: "/sample", generation: "one")
        try store.markRoot("/sample", count: 3, issue: nil, available: true, completed: true)
        XCTAssertEqual(try store.query("yinyue").items.first?.name, "音乐")
        XCTAssertEqual(try store.query("yinhang").items.first?.name, "银行流水")
        XCTAssertEqual(try store.query("chongqing").items.first?.name, "重庆")
    }
    func testShortQueriesLookOnlyInNames() throws {
        XCTAssertFalse(try XCTUnwrap(SearchText.matchExpression("us")).contains("words"))
        XCTAssertFalse(try XCTUnwrap(SearchText.matchExpression("u")).contains("words"))
        XCTAssertTrue(try XCTUnwrap(SearchText.matchExpression("my report")).contains("words"))
        let store = try SearchStore(directory: directory())
        let items = [SearchItem(path: "/Users/x/plan.txt", name: "plan.txt", kind: .file), SearchItem(path: "/Users/x/usage.txt", name: "usage.txt", kind: .file)]
        try store.upsert(items, root: "/Users/x", generation: "one")
        try store.markRoot("/Users/x", count: 2, issue: nil, available: true, completed: true)
        XCTAssertEqual(try store.query("us").items.map(\.name), ["usage.txt"])
        XCTAssertEqual(try store.query("p").items.map(\.name), ["plan.txt"])
        try store.setAlias("zz", for: items[0].path)
        XCTAssertEqual(try store.query("zz").items.map(\.name), ["plan.txt"])
    }
    func testRescanningUnchangedFilesWritesNothing() throws {
        let dir = try directory(), store = try SearchStore(directory: dir)
        let items = (0..<300).map { SearchItem(path: "/sample/file-\($0).txt", name: "file-\($0).txt", kind: .file, modified: 1_700_000_000.123456 + Double($0)) }
        try store.upsert(items, root: "/sample", generation: "one")
        try store.finishScan(root: "/sample", generation: "one", complete: true)
        let log = dir.appendingPathComponent("index.sqlite-wal").path
        func written() throws -> Int { try XCTUnwrap(FileManager.default.attributesOfItem(atPath: log)[.size] as? Int) }
        let before = try written()
        try store.upsert(items, root: "/sample", generation: "two")
        try store.finishScan(root: "/sample", generation: "two", complete: true)
        XCTAssertEqual(try written(), before)
        try store.upsert(Array(items.dropLast()), root: "/sample", generation: "three")
        try store.finishScan(root: "/sample", generation: "three", complete: true)
        XCTAssertGreaterThan(try written(), before)
        try store.markRoot("/sample", count: 299, issue: nil, available: true, completed: true)
        XCTAssertTrue(try store.query("file-299").items.filter { $0.name == "file-299.txt" }.isEmpty)
        XCTAssertEqual(try store.query("file-298").items.first?.name, "file-298.txt")
    }
    func testOneUnreadableFolderKeepsItsRowsButNotOtherDeletedFiles() throws {
        let base = try directory(), root = base.appendingPathComponent("files"), locked = root.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        for name in ["gone.txt", "kept.txt", "locked/inner.txt"] { try Data().write(to: root.appendingPathComponent(name)) }
        let store = try SearchStore(directory: base.appendingPathComponent("db"))
        func scan() throws -> SearchFileScanner.Report {
            let generation = UUID().uuidString
            let report = try SearchFileScanner.scan(root: root, preferences: SearchPreferences(), cancellation: SearchCancellation()) { try store.upsert($0, root: root.path, generation: generation) }
            try store.finishScan(root: root.path, generation: generation, complete: report.reconcilable, unreadable: report.unreadable)
            return report
        }
        XCTAssertTrue(try scan().complete)
        try store.markRoot(root.path, count: 3, issue: nil, available: true, completed: true)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        try XCTSkipIf(FileManager.default.isReadableFile(atPath: locked.path), "Permissions do not apply to this user")
        try FileManager.default.removeItem(at: root.appendingPathComponent("gone.txt"))
        let report = try scan()
        XCTAssertFalse(report.complete); XCTAssertEqual(report.unreadable, [locked.path])
        XCTAssertTrue(try store.query("gone.txt").items.isEmpty)
        XCTAssertEqual(try store.query("inner.txt").items.first?.name, "inner.txt")
        XCTAssertEqual(try store.query("kept.txt").items.first?.name, "kept.txt")
        // An unreadable or missing root removes nothing.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: root.path)
        XCTAssertFalse(try scan().available)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        try FileManager.default.moveItem(at: root, to: base.appendingPathComponent("elsewhere"))
        XCTAssertFalse(try scan().reconcilable)
        XCTAssertEqual(try store.query("kept.txt").items.first?.name, "kept.txt")
        XCTAssertEqual(try store.query("inner.txt").items.first?.name, "inner.txt")
    }
    func testOneBrokenApplicationDoesNotKeepUninstalledOnes() throws {
        let root = try directory(), store = try SearchStore(directory: directory())
        func app(_ name: String) throws -> URL {
            let bundle = root.appendingPathComponent(name + ".app")
            try FileManager.default.createDirectory(at: bundle.appendingPathComponent("Contents"), withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "test." + name, "CFBundleName": name], format: .xml, options: 0)
                .write(to: bundle.appendingPathComponent("Contents/Info.plist"))
            return bundle
        }
        let removed = try app("Removed"), broken = try app("Broken")
        try store.replaceApplications(ApplicationCatalog.scan(roots: [root]).items, complete: true)
        let report = ApplicationCatalog.Report(items: [], issues: ["Could not read application metadata"], unreadable: [broken.path])
        XCTAssertTrue(report.complete)
        try store.replaceApplications(report.items, complete: report.complete, unreadable: report.unreadable)
        XCTAssertTrue(try store.query("Removed").items.isEmpty, removed.path)
        XCTAssertEqual(try store.query("Broken").items.first?.path, broken.path)
        // A folder named .app without a readable bundle reports itself but not an incomplete scan.
        try Data().write(to: root.appendingPathComponent("Empty.app"))
        let scan = ApplicationCatalog.scan(roots: [root])
        XCTAssertTrue(scan.complete); XCTAssertFalse(scan.issues.isEmpty)
        XCTAssertEqual(scan.unreadable, [root.path + "/Empty.app"])
    }
    func testCatalogIgnoresChurnInsideBundles() {
        for path in ["/Applications/Tool.app", "/Applications/Vendor", "/Applications/Tool.app/Contents", "/Applications/Tool.app/Contents/Info.plist"] {
            XCTAssertTrue(ApplicationCatalog.affectsCatalog(path), path)
        }
        for path in ["/Applications/Tool.app/Contents/MacOS/tool", "/Applications/Tool.app/Contents/Resources/en.lproj/InfoPlist.strings", "/Applications/Tool.app/Contents/Helpers/Inner.app/Contents/Info.plist"] {
            XCTAssertFalse(ApplicationCatalog.affectsCatalog(path), path)
        }
    }
    func testLocalizedNamesComeOnlyFromPreferredLanguages() throws {
        let bundle = try directory().appendingPathComponent("Poly.app")
        for (language, name) in [("ja", "日本語名"), ("fr", "Nom"), ("zh_CN", "中文名")] {
            let folder = bundle.appendingPathComponent("Contents/Resources/\(language).lproj")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("\"CFBundleDisplayName\" = \"\(name)\";\n".utf8).write(to: folder.appendingPathComponent("InfoPlist.strings"))
        }
        // A better match without its own table must not hide the usable one.
        try FileManager.default.createDirectory(at: bundle.appendingPathComponent("Contents/Resources/zh-Hans.lproj"), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "test.poly", "CFBundleName": "Poly"], format: .xml, options: 0)
            .write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        let loaded = try XCTUnwrap(Bundle(url: bundle))
        XCTAssertEqual(ApplicationCatalog.localizedNames(of: loaded, languages: ["zh-Hans-CN", "ja-JP"]), ["中文名", "日本語名"])
        XCTAssertEqual(ApplicationCatalog.localizedNames(of: loaded, languages: ["de-DE"]), [])
    }
    func testEnglishLookupStopsAfterExhaustingMissingTables() throws {
        let app = try directory().appendingPathComponent("Plain.app")
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/Resources/en.lproj"), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "test.plain", "CFBundleName": "Plain"], format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        let loaded = try XCTUnwrap(Bundle(url: app))
        XCTAssertEqual(ApplicationCatalog.localizedNames(of: loaded, languages: ["en-US", "en"]), [])
    }
    func testKeysFromAnOlderVersionAreDerivedAgainForUnchangedFiles() throws {
        let dir = try directory(), items = [SearchItem(path: "/sample/音乐", name: "音乐", kind: .folder, modified: 1)]
        func scan(_ store: SearchStore) throws { try store.upsert(items, root: "/sample", generation: "scan"); try store.finishScan(root: "/sample", generation: "scan", complete: true) }
        try scan(SearchStore(directory: dir))
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = [dir.appendingPathComponent("index.sqlite").path, "UPDATE entries SET words='old',grams='old'; UPDATE filenames SET words='old',grams='old'; PRAGMA user_version=1;"]
        try process.run(); process.waitUntilExit(); XCTAssertEqual(process.terminationStatus, 0)
        let store = try SearchStore(directory: dir)
        try store.markRoot("/sample", count: 1, issue: nil, available: true, completed: true)
        XCTAssertTrue(try store.query("yinyue").items.isEmpty)
        try scan(store)
        XCTAssertEqual(try store.query("yinyue").items.first?.name, "音乐")
    }
}
