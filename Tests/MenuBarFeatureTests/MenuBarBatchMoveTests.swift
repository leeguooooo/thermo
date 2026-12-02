import MenuBarCore
import XCTest
@testable import MenuBarFeature

@MainActor
final class MenuBarBatchMoveTests: XCTestCase {
    final class Session: MenuBarVisibilitySession {
        var invalidations = 0
        func activate(completion: @escaping @MainActor (String?) -> Void) { completion(nil) }
        func invalidate() -> String? { invalidations += 1; return nil }
    }

    func testReviewedMoveSkipsChangedAndProtectedAppsPersistsOnceAndRestoresPresentation() throws {
        let suite = "MenuBarBatchMoveTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let apps = (1...18).map { ManagedMenuBarApp(id: "org.example.review.\($0)", name: "Fixture \($0)") }
            + [ManagedMenuBarApp(id: "com.apple.test-fixture", name: "System fixture")]
        let ids = Set(apps.map(\.id))
        var configurations: [MenuBarConfiguration] = [], sessions: [Session] = []
        let controller = MenuBarSessionController { config in
            configurations.append(config)
            let session = Session(); sessions.append(session); return session
        }
        defaults.set(true, forKey: MenuBarManager.enabledKey)
        defaults.set(false, forKey: MenuBarShortcuts.preferenceKey)
        let model = MenuBarManager(defaults: defaults, initialApps: apps, accessibilityTrusted: { true },
                                   controller: controller, capabilityAvailable: { true }, runningBundles: { ids }, discover: { apps })
        defer { model.shutdown() }
        model.start()
        model.setReveal(.collapsed)
        let plan = try XCTUnwrap(model.movePlan(for: ids.union(["org.example.absent"])))
        XCTAssertEqual(plan.entries.count, 18)
        model.assign(apps[0].id, to: .alwaysHidden)
        let before = configurations.count
        let submitted = ids.subtracting([apps[1].id]).union(["org.example.absent"])
        let moved = model.move(plan, included: submitted, to: .hidden)
        XCTAssertEqual(moved, Set(apps[2..<18].map(\.id)))
        XCTAssertEqual(configurations.count, before + 1, "one visibility application for the entire batch")
        let stored = try MenuBarSectionStore(defaults: defaults).read()
        XCTAssertEqual(stored[apps[0].id], .alwaysHidden)
        XCTAssertEqual(stored[apps[1].id], .visible)
        XCTAssertEqual(stored["com.apple.test-fixture"], .visible)
        XCTAssertEqual(stored["org.example.absent"], .visible)
        XCTAssertEqual(model.move(plan, included: submitted, to: .hidden), [])
        XCTAssertEqual(configurations.count, before + 1)
        model.restoreAll()
        XCTAssertEqual(controller.state, .visible)
        XCTAssertEqual(try MenuBarSectionStore(defaults: defaults).read(), stored)
        XCTAssertTrue(sessions.allSatisfy { $0.invalidations > 0 })
    }
}
