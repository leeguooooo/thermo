import SearchCore
import ThermoL10n
import XCTest
@testable import SearchFeature

@MainActor final class SearchCommandTests: XCTestCase {
    private func titles(_ query: String) -> [String] { SearchCommand.matches(query).commands.map(\.title) }

    func testNamesInBothLanguagesAndPinyin() {
        XCTAssertEqual(titles("wifi").first, "Wi-Fi"); XCTAssertEqual(titles("Wi-Fi").first, "Wi-Fi")
        XCTAssertEqual(titles("蓝牙"), ["Bluetooth"]); XCTAssertEqual(titles("lanya"), ["Bluetooth"])
        XCTAssertEqual(titles("锁屏"), ["Lock Screen"]); XCTAssertEqual(titles("suoping"), ["Lock Screen"])
        XCTAssertEqual(titles("dark mode"), ["Switch Light or Dark Appearance"])
        XCTAssertEqual(titles("开机启动"), ["Login Items"])
        XCTAssertTrue(SearchCommand.matches("bluetooth").exact); XCTAssertFalse(SearchCommand.matches("blue").exact)
    }
    func testUnrelatedWordsShowNoCommand() {
        for word in ["", "sa", "safari", "chrome", "wechat", "微信", "备", "notes", "xyz"] { XCTAssertEqual(titles(word), [], word) }
    }
    func testIdentifiersAreUniqueAndEveryNameIsTranslated() {
        XCTAssertEqual(Set(SearchCommand.all.map(\.id)).count, SearchCommand.all.count)
        L10n.override = .simplifiedChinese; defer { L10n.override = nil }
        for command in SearchCommand.all where !["Wi-Fi", "VPN"].contains(command.title) { XCTAssertNotEqual(command.name, command.title) }
    }

    private final class Runs: @unchecked Sendable {
        private let lock = NSLock(); private var values: [SearchCommand.Action] = []
        func add(_ action: SearchCommand.Action) { lock.lock(); values.append(action); lock.unlock() }
        var all: [SearchCommand.Action] { lock.lock(); defer { lock.unlock() }; return values }
    }
    private func item(_ name: String) -> SearchItem { .init(path: "/Applications/\(name).app", name: name, kind: .application) }
    private func search(_ query: String, items: [SearchItem], runs: Runs) async throws -> LocalSearchModel {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("thermo-command-search-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let model = LocalSearchModel(directory: root, executeQuery: { term, _, _, _ in .init(query: term, items: items) })
        model.performCommand = { runs.add($0) }
        model.query = query
        for _ in 0..<100 where model.searching { try await Task.sleep(nanoseconds: 10_000_000) }
        return model
    }
    private func window(_ pid: pid_t, _ app: String, _ title: String) -> OpenWindow { .init(pid: pid, app: app, appPath: nil, title: title) }
    func testWindowsAreFoundByTitleAndSeveralByApp() {
        let windows = [window(1, "Safari", "Swift Forums"), window(1, "Safari", "季度计划 - 飞书文档"), window(2, "Notes", "Sleep")]
        func titles(_ query: String) -> [String] { OpenWindow.matches(query, in: windows).map(\.title) }
        XCTAssertEqual(titles("forum"), ["Swift Forums"])
        XCTAssertEqual(titles("计划"), ["季度计划 - 飞书文档"])
        XCTAssertEqual(titles("safari swift"), ["Swift Forums"])
        XCTAssertEqual(titles("safari"), ["Swift Forums", "季度计划 - 飞书文档"])
        // One window: opening the app already does it. Letters inside a word are not a match.
        XCTAssertEqual(titles("notes"), [])
        XCTAssertEqual(titles("orum"), [])
        XCTAssertEqual(titles("sw"), [])
    }
    func testAWindowWaitsBelowResultsAndKeepsItsOwnTitle() async throws {
        let runs = Runs(), model = try await search("", items: [item("Forum.app")], runs: runs), forum = window(1, "Safari", "Sleep forum")
        model.listWindows = { _ in [forum] }; model.listShortcuts = { [] }
        model.refreshWindows()
        model.query = "forum"
        for _ in 0..<200 where model.searching || model.commands.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(model.commands.map(\.name), ["Sleep forum"])
        XCTAssertEqual(model.selection, model.visibleItems.first?.id)
        model.run(try XCTUnwrap(model.commands.first))
        for _ in 0..<100 where runs.all.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(runs.all, [.window(forum)])
        model.forgetWindows(); model.submit()
        XCTAssertTrue(model.commands.isEmpty)
        model.stop(); await model.finishStopping()
    }
    func testShortcutListIsReadWithAndWithoutIdentifiers() {
        let id = "6F0B8E3C-5D1C-4F5E-9B0A-0C6B0E3B7A11"
        XCTAssertEqual(AppleShortcut.parse("整理下载 (\(id))\nResize (half) (\(id))\n\nOld (mac)\n"),
                       [.init(name: "整理下载", identifier: id), .init(name: "Resize (half)", identifier: id), .init(name: "Old (mac)", identifier: nil)])
    }
    func testAShortcutIsFoundByNameAndRunsOnlyWhenChosen() async throws {
        let runs = Runs(), model = try await search("", items: [item("整理")], runs: runs), tidy = AppleShortcut(name: "整理下载", identifier: "A")
        model.listWindows = { _ in [] }; model.listShortcuts = { [tidy, .init(name: "Resize", identifier: "B")] }
        model.refreshWindows()
        model.query = "zhengli"
        for _ in 0..<200 where model.searching || model.commands.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(model.commands.map(\.name), ["整理下载"])
        XCTAssertEqual(model.selection, model.visibleItems.first?.id); XCTAssertTrue(runs.all.isEmpty)
        model.run(try XCTUnwrap(model.commands.first))
        for _ in 0..<100 where runs.all.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(runs.all, [.shortcut(tidy)])
        model.stop(); await model.finishStopping()
    }
    func testAShortcutThatFailsIsReportedAndALongOneIsLeftRunning() throws {
        let slow = FileManager.default.temporaryDirectory.appendingPathComponent("thermo-slow-shortcut-" + UUID().uuidString)
        try "#!/bin/sh\nsleep 1\nexit 1\n".write(to: slow, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: slow.path)
        defer { try? FileManager.default.removeItem(at: slow) }
        let shortcut = AppleShortcut(name: "x", identifier: nil)
        XCTAssertThrowsError(try shortcut.run(tool: "/usr/bin/false"))
        XCTAssertNoThrow(try shortcut.run(tool: "/usr/bin/true"))
        XCTAssertNoThrow(try shortcut.run(tool: slow.path, patience: 0.1))
    }
    func testAFullNameIsSelectedAndReturnRunsIt() async throws {
        let runs = Runs(), model = try await search("锁屏", items: [item("锁屏助手")], runs: runs)
        XCTAssertEqual(model.selection, "command.Lock Screen")
        model.openSelected()
        for _ in 0..<100 where runs.all.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(runs.all, [.lockScreen])
        model.stop(); await model.finishStopping()
    }
    func testABeginningStaysBelowTheBestResults() async throws {
        let items = (0..<6).map { item("Blue\($0)") }
        let runs = Runs(), model = try await search("blue", items: items, runs: runs)
        XCTAssertEqual(model.selection, items[0].id)
        for _ in 0..<4 { model.move(1) }
        XCTAssertEqual(model.selection, "settings.com.apple.BluetoothSettings")
        model.move(1); XCTAssertEqual(model.selection, items[4].id)
        XCTAssertTrue(runs.all.isEmpty)
        model.stop(); await model.finishStopping()
    }
}
