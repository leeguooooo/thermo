import AppKit
import MenuBarCore
import XCTest
@testable import MenuBarFeature

@MainActor final class CardPanelTests: XCTestCase {
    func testSpreadAndFlipKeepAllCardsAndSearchClearsOnReopen() throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Requires glass") }
        let deck = Deck(vitals: Vitals(), access: Access())
        defer { deck.vitals.stop() }
        deck.style = .deck
        deck.open()
        deck.grab = (CGVector(dx: -100, dy: 0), 1)
        XCTAssertEqual(deck.letGo(velocity: .zero), .flipped)
        XCTAssertEqual(deck.front, .storage)
        deck.grab = (CGVector(dx: 0, dy: 120), 1)
        XCTAssertEqual(deck.letGo(velocity: .zero), .spread)
        deck.show(.network)
        XCTAssertFalse(deck.isSpread)
        XCTAssertEqual(deck.front, .network)
        XCTAssertEqual(Set(deck.order), Set(Suit.allCases))
        deck.tray.beads = ["Studio Notes", "Calendar"].map { Bead(id: $0, name: $0, icon: NSImage()) }
        deck.tray.query = "sn"
        XCTAssertEqual(deck.tray.shown.map(\.name), ["Studio Notes"])
        deck.close()
        deck.style = .pane
        deck.open(on: .memory)
        XCTAssertEqual(deck.pane.focus, .memory)
        XCTAssertEqual(deck.tray.query, "")
        deck.close()
    }

    func testHitTargetsMatchEachTileWhenExpanded() throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Requires glass") }
        let pane = Pane()
        for rows in 1...4 {
            pane.rows = rows
            for focus in [nil, Suit.cpu, .memory, .storage, .network, .access] {
                pane.open(from: .zero, home: .zero, on: focus)
                pane.arrive()
                for suit in Suit.allCases {
                    let frame = PaneMap.place(suit, focus: focus, rows: rows).0
                    XCTAssertEqual(pane.suit(at: CGPoint(x: frame.midX, y: frame.midY)), suit)
                    XCTAssertFalse(frame.intersects(PaneMap.settings(rows)))
                }
            }
        }
    }

    func testTrafficCounterResetDoesNotCreateSpike() throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Requires glass") }
        var meter = TrafficMeter()
        XCTAssertNil(meter.take(.init(down: 500, up: 80), at: 1))
        let next = meter.take(.init(down: 15, up: 120), at: 3)
        XCTAssertEqual(next?.down, 0)
        XCTAssertEqual(next?.up, 20)
    }

    func testTemporaryRevealDoesNotPersistOrOverrideRecovery() async throws {
        let suite = "thermo.cards." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let bundle = "org.example.notes"
        let manager = MenuBarManager(defaults: defaults, accessibilityTrusted: { true },
            shortcutBackend: MenuBarShortcutTests.Backend(),
            controller: MenuBarSessionController { _ in MenuBarModuleTests.Session() },
            capabilityAvailable: { true }, runningBundles: { [bundle] }, discover: { [] })
        defer { manager.shutdown(); defaults.removePersistentDomain(forName: suite) }
        manager.setEnabled(true)
        manager.assign(bundle, to: .hidden)
        manager.setReveal(.collapsed)
        XCTAssertEqual(manager.state, .applied)
        XCTAssertTrue(manager.revealTemporarily(bundle, duration: 1_000_000))
        XCTAssertEqual(manager.state, .visible)
        XCTAssertEqual(manager.sections[bundle], .hidden)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(manager.state, .applied)
        XCTAssertTrue(manager.revealTemporarily(bundle, duration: 1_000_000))
        manager.restoreAll()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(manager.state, .visible)
        XCTAssertEqual(manager.reveal, .all)
        await manager.finishDiscovery()
    }
}
