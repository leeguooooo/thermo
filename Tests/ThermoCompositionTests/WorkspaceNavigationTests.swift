import ModuleKit
import NativeFeatureAPI
import ThermoL10n
import XCTest
@testable import ThermoShell

@MainActor final class WorkspaceNavigationTests: ThermoCompositionTestCase {
    func testDisabledFeatureCanBeFoundAndReviewedWithoutStartingIt() throws {
        let suite = "thermo-jump-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let manifest = BuiltinModuleManifests.space
        defaults.set(false, forKey: ModuleCenter.key(manifest.id))
        var starts = 0
        let center = ModuleCenter(defaults: defaults, startBuiltin: { _ in starts += 1 })
        var items = WorkspaceDestination.catalog(center)
        XCTAssertEqual(Set(items.map(\.id)).count, items.count)
        var hit = try XCTUnwrap(WorkspaceDestination.matches(items, query: "duplicates").first { $0.id == "manage:" + manifest.id })
        XCTAssertEqual(hit.target, .manage(manifest.id))
        XCTAssertTrue(hit.isDisabledFeature)
        XCTAssertFalse(center.isOn(manifest.id))
        defaults.set(true, forKey: ModuleCenter.key(manifest.id))
        items = WorkspaceDestination.catalog(center)
        hit = try XCTUnwrap(WorkspaceDestination.matches(items, query: "duplicates").first)
        XCTAssertEqual(hit.target, .page(.native(.init(manifest.id, "duplicates"))))
        XCTAssertFalse(items.contains { $0.id == "manage:" + manifest.id })
        XCTAssertEqual(starts, 0)
    }

    func testCategoryAndStatusPartitionAllRegisteredFeatures() {
        XCTAssertFalse(BuiltinModuleManifests.all.contains { WorkspaceArea(module: $0.id) == .extensions })
        XCTAssertEqual(WorkspaceArea(module: "com.example.custom"), .extensions)
        let on: ModuleCenter.FeatureSwitch = (BuiltinModuleManifests.focus, true, true)
        let off: ModuleCenter.FeatureSwitch = (BuiltinModuleManifests.focus, false, true)
        XCTAssertTrue(FeatureListScope.all.includes(off))
        XCTAssertTrue(FeatureListScope.enabled.includes(on))
        XCTAssertFalse(FeatureListScope.enabled.includes(off))
        XCTAssertTrue(FeatureListScope.disabled.includes(off))
    }

    func testHistorySkipsUnavailablePagesAndNewNavigationDropsOldForwardBranch() {
        var trail = WorkspaceTrail()
        trail.record(from: .overview, to: .sensors)
        trail.record(from: .sensors, to: .memory)
        trail.record(from: .memory, to: .settings)
        XCTAssertEqual(trail.step(.back, from: .settings, allowed: { $0 != .memory }), .sensors)
        XCTAssertEqual(trail.step(.forward, from: .sensors, allowed: { _ in true }), .settings)
        XCTAssertEqual(trail.step(.back, from: .settings, allowed: { _ in true }), .sensors)
        trail.record(from: .sensors, to: .fans)
        XCTAssertNil(trail.next(.forward, current: .fans, allowed: { _ in true }))
        XCTAssertEqual(trail.step(.back, from: .fans, allowed: { _ in true }), .sensors)
    }

    func testFavoritesAndRecentsStoreOnlyStableIdentifiers() throws {
        let suite = "thermo-jump-recents-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let route = MainPage.native(.init(BuiltinModuleManifests.performance.id, "memory", context: ["inspect": .text("/private/customer")]))
        let id = WorkspaceDestination.pageID(route)
        XCTAssertEqual(id, BuiltinModuleManifests.performance.id + ":memory")
        for n in 0..<12 { WorkspaceShortlist.remember("test:\(n)", in: defaults) }
        WorkspaceShortlist.remember(id, in: defaults)
        WorkspaceShortlist.remember(id, in: defaults)
        let ids = WorkspaceShortlist.ids(defaults.string(forKey: WorkspaceShortlist.recentsKey) ?? "")
        XCTAssertEqual(ids.count, 8)
        XCTAssertEqual(ids.first, id)
        XCTAssertEqual(Set(ids).count, 8)
        let pins = WorkspaceShortlist.toggling(id, in: "")
        XCTAssertEqual(WorkspaceShortlist.toggling(id, in: pins), "")
    }
}
