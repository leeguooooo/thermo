import MenuBarCore
import XCTest
@testable import MenuBarFeature

@MainActor final class MenuBarShelfTests: XCTestCase {
    func testShelfOrdersRunningAppsAndFiltersWithoutChangingAssignments() async {
        let suite = "Shelf." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let apps = ["org.alpha", "org.beta", "org.gamma", "org.closed", "com.apple.system", "dev.thermo.qa"]
            .map { ManagedMenuBarApp(id: $0, name: $0.uppercased()) }
        let running = Set(apps.map(\.id)).subtracting(["org.closed"])
        let manager = MenuBarManager(defaults: defaults, initialApps: apps, accessibilityTrusted: { true },
            shortcutBackend: MenuBarShortcutTests.Backend(), capabilityAvailable: { true },
            runningBundles: { running }, discover: { [] })
        defer { manager.shutdown(); defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(manager.shelfApps(matching: "").isEmpty)
        manager.setEnabled(true)
        manager.assign("org.beta", to: .hidden)
        manager.assign("org.gamma", to: .alwaysHidden)
        XCTAssertEqual(manager.shelfApps(matching: "").map(\.id), ["org.beta", "org.gamma", "org.alpha"])
        XCTAssertEqual(manager.shelfApps(matching: "  BeTa ").map(\.id), ["org.beta"])
        XCTAssertEqual(manager.sections["org.gamma"], .alwaysHidden)
        XCTAssertEqual(manager.reveal, .all)
        manager.setEnabled(false)
        XCTAssertTrue(manager.shelfApps(matching: "").isEmpty)
        await manager.finishDiscovery()
    }
}
