import AppKit
import HotkeyCore
import ModuleKit
import NativeFeatureAPI
import SwiftUI
import ThermoL10n
import XCTest
@testable import WindowLayoutsFeature

@MainActor final class WindowLayoutsModuleTests: XCTestCase {
    private let manifest = BuiltinModuleManifests.windowLayouts
    private let area = DisplayArea(id: 1, frame: .init(x: 0, y: 0, width: 1000, height: 800), visible: .init(x: 0, y: 0, width: 1000, height: 800))
    private var trusted = true, asked = 0, opened = 0, refusals = 0
    private var origins: [WindowRequestOrigin] = []
    private func system() -> WindowLayoutsModel.System {
        .init(trusted: { self.trusted }, askForAccess: { self.asked += 1 }, openSettings: { self.opened += 1 },
              target: { self.origins.append($0); return .init(pid: 1) }, displays: { .init([self.area]) }, refuse: { self.refusals += 1 })
    }
    private func model(_ backend: FakeHotkeys, window: FakeWindow, saved: Data? = nil, enabled: @escaping () -> Bool = { true }) -> WindowLayoutsModel {
        .init(enabled: enabled, system: system(), engine: .init(lookup: { _ in window }, pause: {})) { action in
            .init(backend: backend, reserved: .init(thermo: { [] }, system: { [] }, voiceOver: { false }), read: { saved }, write: { _ in }, action: action)
        }
    }

    func testManifestIsOffByDefaultAndDeclaresItsPageAndMenu() {
        XCTAssertTrue(manifest.problems().isEmpty, manifest.problems().joined(separator: "\n"))
        XCTAssertFalse(manifest.enabledByDefault)
        XCTAssertEqual(manifest.entries.map(\.kind), [.page, .menuBarItem])
        XCTAssertTrue(BuiltinModuleFootprints.footprint(manifest.id).globalShortcuts)
    }
    func testOffCreatesNothingAndSwitchingOffReleasesShortcutsAndOldMenus() async throws {
        let backend = FakeHotkeys(), window = FakeWindow(.init(x: 10, y: 10, width: 300, height: 200)); var on = false, made = 0
        let key = WindowShortcuts.suggested[0].1, saved = try JSONEncoder().encode(["leftHalf": key])
        let definition = WindowLayoutsFeature.definition { gate in made += 1; return self.model(backend, window: window, saved: saved, enabled: gate) }
        let store = NativeFeatureStore(definitions: [definition], enabled: { _ in on }), route = NativeFeatureRoute(manifest.id, "home"), menu = NativeUIEntryRef(manifest.id, "tools")
        store.startBackground(manifest.id); XCTAssertNil(store.page(route)); XCTAssertNil(store.menuContent(menu)); XCTAssertEqual(made, 0)
        on = true; store.startBackground(manifest.id)
        XCTAssertEqual(made, 1); XCTAssertEqual(backend.active.count, 1); XCTAssertNotNil(store.page(route)); XCTAssertEqual(asked, 0)
        let content = try XCTUnwrap(store.menuContent(menu)), status = content.items(.status)
        guard case let .submenu(_, _, nodes)? = status.first, status.count == 1 else { return XCTFail("one submenu in the status menu") }
        let actions = nodes.compactMap { node -> NativeMenuAction? in if case let .action(action) = node { return action }; return nil }
        XCTAssertEqual(actions.count, WindowLayout.allCases.count)
        if let drain = try store.prepareStop(manifest.id) { await drain.finish() }
        XCTAssertTrue(backend.active.isEmpty); XCTAssertFalse(store.status(manifest.id).modelLoaded)
        actions.forEach { $0.perform() }; XCTAssertTrue(origins.isEmpty); XCTAssertEqual(window.writes, 0)
    }
    func testAShortcutArrangesTheFrontWindowAndThePanelMeansTheAppBehindIt() async {
        let window = FakeWindow(.init(x: 10, y: 10, width: 300, height: 200)), model = model(FakeHotkeys(), window: window)
        await model.arrange(.leftHalf)?.value
        XCTAssertEqual(window.rect, .init(x: 0, y: 0, width: 500, height: 800)); XCTAssertNil(model.problem)
        guard case let .action(first)? = WindowLayoutsMenu.nodes(model, placement: .popover).first else { return XCTFail("plain list in the panel") }
        first.perform(); XCTAssertEqual(origins, [.frontApp, .thermoPanel])
        await model.finishStop()
    }
    func testWithoutPermissionNothingMovesAndOnlyTheButtonAsks() async {
        trusted = false
        let window = FakeWindow(.init(x: 10, y: 10, width: 300, height: 200)), model = model(FakeHotkeys(), window: window)
        model.start(); model.refresh(); XCTAssertFalse(model.trusted)
        XCTAssertNil(model.arrange(.leftHalf)); XCTAssertEqual(refusals, 1); XCTAssertNotNil(model.problem)
        XCTAssertEqual(window.writes, 0); XCTAssertEqual(asked, 0)
        model.requestAccess(); XCTAssertEqual(asked, 1); model.openSettings(); XCTAssertEqual(opened, 1)
        trusted = true; model.refresh(); XCTAssertTrue(model.trusted)
        window.problem = .fullScreen
        await model.arrange(.leftHalf)?.value
        XCTAssertEqual(refusals, 2); XCTAssertEqual(model.problem, WindowRefusal.fullScreen.text)
        window.problem = nil
        await model.arrange(.leftHalf)?.value
        XCTAssertNil(model.problem)
    }
    func testEveryTextIsTranslated() {
        let language = L10n.override; L10n.override = .simplifiedChinese; defer { L10n.override = language }
        var texts = WindowLayout.allCases.map(\.title) + WindowLayoutGroup.allCases.map(\.title)
        texts += [manifest.name, manifest.summary] + WindowLayoutsFeature.registration().permissionDescriptions
        for text in texts { XCTAssertNotEqual(tr(text), text, text) }
    }
    func testThePageDrawsOffscreen() throws {
        _ = NSApplication.shared
        trusted = false
        let model = model(FakeHotkeys(), window: FakeWindow(.zero)); model.start(); model.refresh(); model.shortcuts.addSuggested()
        let host = NSHostingView(rootView: WindowLayoutsPage(model: model, shortcuts: model.shortcuts).frame(width: 900, height: 1200).background(Color.black).preferredColorScheme(.dark))
        host.frame = .init(x: 0, y: 0, width: 900, height: 1200); host.appearance = NSAppearance(named: .darkAqua); host.layoutSubtreeIfNeeded()
        let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds)); host.cacheDisplay(in: host.bounds, to: image)
        if let path = ProcessInfo.processInfo.environment["THERMO_WINDOW_LAYOUTS_SNAPSHOT"] { try image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path)) }
        XCTAssertGreaterThan(host.fittingSize.width, 0)
    }
}
