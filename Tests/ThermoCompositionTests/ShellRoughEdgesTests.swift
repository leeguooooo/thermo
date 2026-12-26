import AgentCore
import AppKit
import ModuleKit
import ThermoL10n
import XCTest
@testable import ThermoShell
@testable import ThermoComposition

@MainActor final class ShellRoughEdgesTests: ThermoCompositionTestCase {
    private func defaults() throws -> UserDefaults {
        let name = "thermo-shell-edges-" + UUID().uuidString
        let result = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { result.removePersistentDomain(forName: name) }
        return result
    }

    /// The first showing after launch closes the popover and shows it again to join the front Space.
    func testPanelShownAgainRightAfterClosingKeepsItsLiveReadings() async throws {
        _ = NSApplication.shared
        let delegate = AppDelegate()
        var reported: [Bool] = []
        delegate.panelVisibilityChanged = { reported.append($0) }
        let popover = delegate.popover
        popover.animates = false
        popover.delegate = delegate
        popover.contentViewController = NSViewController()
        popover.contentViewController?.view = NSView(frame: NSRect(x: 0, y: 0, width: 120, height: 80))
        let anchor = NSWindow(contentRect: NSRect(x: 200, y: 500, width: 20, height: 20), styleMask: .borderless, backing: .buffered, defer: false)
        anchor.isReleasedWhenClosed = false
        anchor.orderFrontRegardless()
        defer { popover.delegate = nil; popover.close(); anchor.orderOut(nil) }
        let view = try XCTUnwrap(anchor.contentView)
        popover.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
        popover.close()
        popover.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(popover.isShown)
        XCTAssertEqual(reported.last, true, "\(reported)")
        popover.close()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(reported.last, false, "\(reported)")
    }

    func testClosingTheHiddenIconNoticeLastsUntilTheIconHasBeenSeenAgain() {
        let monitor = SystemPresentation(helperInteraction: false)
        monitor.iconHidden = true
        XCTAssertTrue(monitor.showsIconNotice)
        monitor.dismissIconNotice()
        monitor.iconHidden = true
        XCTAssertFalse(monitor.showsIconNotice)
        monitor.iconHidden = false
        monitor.iconHidden = true
        XCTAssertTrue(monitor.showsIconNotice)
    }

    func testReopeningTheWindowNeverLandsOnASwitchedOffPage() throws {
        let defaults = try defaults()
        let center = ModuleCenter(defaults: defaults)
        XCTAssertEqual(MainWindow.home(center), .overview)
        XCTAssertEqual(MainWindow.reopened(.memory, center: center), .memory)
        defaults.set(false, forKey: ModuleCenter.key(BuiltinModuleManifests.performance.id))
        XCTAssertEqual(MainWindow.home(center), .settings)
        XCTAssertEqual(MainWindow.reopened(.overview, center: center), .settings)
        XCTAssertEqual(MainWindow.reopened(.features, center: center), .features)
        let connections = MainPage.native(.init(BuiltinModuleManifests.connections.id, "home"))
        defaults.set(true, forKey: ModuleCenter.key(BuiltinModuleManifests.connections.id))
        XCTAssertEqual(MainWindow.reopened(connections, center: center), connections)
    }

    func testBlockedQuitOpensTheSettingsTabThatShowsTheHelper() {
        let previous = MainWindow.state.settingsTab
        defer { MainWindow.state.settingsTab = previous }
        MainWindow.state.settingsTab = .general
        let token = AppExitGuard.beginHelperMaintenance()
        defer { AppExitGuard.endHelperMaintenance(token) }
        var shown: [MainPage] = []
        XCTAssertEqual(AppExitGuard.reply(nativeBlocker: { _ in nil }, show: { shown.append($0) }), .terminateCancel)
        XCTAssertEqual(shown, [.settings])
        XCTAssertEqual(MainWindow.state.settingsTab, .tools)
    }

    func testImportReportsAFeatureThatRefusedToSwitchOff() throws {
        let defaults = try defaults()
        let busy = BuiltinModuleManifests.capture.id, idle = BuiltinModuleManifests.space.id
        defaults.set(true, forKey: ModuleCenter.key(busy)); defaults.set(true, forKey: ModuleCenter.key(idle))
        let center = ModuleCenter(defaults: defaults, prepareBuiltinStop: { id in
            if id == busy { throw NativeModules.StopRefused(description: "recording") }
            return nil
        })
        let file = try SetupShare.encode(.init(modules: [busy: false, idle: false], settings: ["focus.focusMinutes": .int(40)]))
        let review = try SetupShare.review(file, manifests: NativeModules.all, current: defaults)
        XCTAssertEqual(Set(review.switchOff), [busy, idle])
        XCTAssertEqual(SetupImportReview.apply(review, center: center, defaults: defaults), [busy])
        XCTAssertEqual(center.switchIssues[busy], "recording")
        XCTAssertTrue(center.isOn(busy)); XCTAssertFalse(center.isOn(idle))
        XCTAssertEqual(defaults.integer(forKey: "focus.focusMinutes"), 40)
    }

    func testUnreachableMarketIsNotReportedAsAnEmptyOneAndRecovers() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("thermo-market-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        actor Network { var data: Data?; func set(_ value: Data?) { data = value } }
        let network = Network()
        let model = ModuleMarketModel(center: ModuleCenter(defaults: try defaults()),
                                      store: .init(root: folder.appendingPathComponent("modules"), keys: [:]),
                                      cache: StoreCache(directory: folder.appendingPathComponent("cache")),
                                      fetch: { _ in await network.data })
        func refresh() async {
            model.refresh()
            for _ in 0..<200 where model.loading { try? await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertFalse(model.loading)
        }
        await refresh()
        XCTAssertTrue(model.loaded); XCTAssertTrue(model.unreachable); XCTAssertFalse(model.usingCachedCopy)
        await network.set(try JSONEncoder().encode(ModuleRegistry(modules: [])))
        await refresh()
        XCTAssertFalse(model.unreachable)
        await network.set(nil)
        await refresh()
        XCTAssertFalse(model.unreachable); XCTAssertTrue(model.usingCachedCopy)
    }
}
