import AppKit
import MenuBarCore
import SwiftUI
import ThermoL10n
import XCTest
@testable import MenuBarFeature

/// Writes the management window to `CAPTURE_SHOT_DIR` for review; skipped otherwise. No icon is hidden or moved.
@MainActor final class MenuBarScreenshots: XCTestCase {
    private final class Session: MenuBarVisibilitySession {
        func activate(completion: @escaping @MainActor (String?) -> Void) { completion(nil) }
        func invalidate() -> String? { nil }
    }
    func testRender() throws {
        guard let dir = ProcessInfo.processInfo.environment["CAPTURE_SHOT_DIR"] else { throw XCTSkip("no CAPTURE_SHOT_DIR") }
        _ = NSApplication.shared
        let language = L10n.override; L10n.override = .simplifiedChinese; defer { L10n.override = language }
        let apps = [("com.apple.Safari", "Safari"), ("com.apple.Music", "音乐"), ("com.apple.mail", "邮件"), ("com.example.vpn", "Example VPN"),
                    ("com.example.sync", "Example Sync"), ("com.example.clock", "A menu bar app with a rather long name")].map { ManagedMenuBarApp(id: $0.0, name: $0.1) }
        func shot(_ name: String, trusted: Bool = true, available: Bool = true, apps: [ManagedMenuBarApp] = apps, width: CGFloat = 940, _ prepare: (MenuBarManager) -> Void) throws {
            let suite = "MenuBarShots." + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
            let model = MenuBarManager(defaults: defaults, initialApps: apps, accessibilityTrusted: { trusted }, shortcutBackend: MenuBarShortcutTests.Backend(),
                                       controller: MenuBarSessionController { _ in Session() }, capabilityAvailable: { available },
                                       runningBundles: { Set(apps.dropLast().map(\.id)) }, discover: { [] })
            defer { model.shutdown(); defaults.removePersistentDomain(forName: suite) }
            prepare(model)
            let view = NSHostingView(rootView: MenuBarManagerView(model: model).preferredColorScheme(.dark))
            view.sizingOptions = []; view.appearance = NSAppearance(named: .darkAqua); view.frame = CGRect(x: 0, y: 0, width: width, height: width < 900 ? 620 : 740)
            RunLoop.main.run(until: Date().addingTimeInterval(0.5)); view.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir + "/" + name + ".png"))
        }
        try shot("menubar-first", trusted: false, apps: []) { _ in }
        try shot("menubar-unsupported", available: false, width: 760) { _ in }
        try shot("menubar-off") { _ in }
        func arrange(_ model: MenuBarManager) {
            model.setEnabled(true)
            model.assign("com.example.vpn", to: .hidden); model.assign("com.example.sync", to: .hidden); model.assign("com.example.clock", to: .alwaysHidden)
        }
        try shot("menubar-on") { arrange($0); $0.setReveal(.collapsed) }
        try shot("menubar-narrow", width: 760) { arrange($0); $0.setReveal(.hidden) }
    }
}
