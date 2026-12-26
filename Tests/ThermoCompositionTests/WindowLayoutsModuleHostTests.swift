import CaptureCore
import ModuleKit
import NativeFeatureAPI
import XCTest
@testable import CaptureFeature
@testable import MenuBarFeature
@testable import SearchFeature
@testable import ThermoComposition
@testable import ThermoShell
@testable import ToolsFeature
@testable import WindowLayoutsFeature

@MainActor final class WindowLayoutsModuleHostTests: ThermoCompositionTestCase {
    private let id = BuiltinModuleManifests.windowLayouts.id
    func testRegistryOwnsThePageAndOffStaysCold() {
        XCTAssertEqual(MainPage(argument: "windows"), .native(.init(id, "home")))
        XCTAssertEqual(ShellNativeCatalog.catalog.menuEntries.filter { $0.ref.module == id }.map(\.hasContent), [true])
        let name = "thermo-windows-host-" + UUID().uuidString, defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let models = ShellState(defaults: defaults), center = ModuleCenter(defaults: defaults)
        XCTAssertFalse(center.isOn(id), "off until the person switches it on")
        XCTAssertFalse(center.shows(.native(.init(id, "home"))))
        XCTAssertNil(models.nativeFeatures.page(.init(id, "home"))); XCTAssertFalse(models.nativeFeatures.status(id).modelLoaded)
    }
    /// The feature reads the other features' saved shortcuts by key; this fails when one of them changes.
    func testReservedShortcutsMatchTheFeaturesThatOwnThem() throws {
        let name = "thermo-windows-reserved-" + UUID().uuidString, defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        func reserved() -> Set<String> { Set(ReservedShortcuts.thermoShortcuts(defaults).map { "\($0.modifiers):\($0.keyCode)" }) }
        let menuBar = [MenuBarShortcuts.toggleBinding, MenuBarShortcuts.restoreBinding].map { "\($0.modifiers):\($0.keyCode)" }
        let search = "\(LocalSearchShortcut.optionSpace.modifiers):\(LocalSearchShortcut.optionSpace.keyCode)"
        XCTAssertEqual(reserved(), Set(menuBar + [search] + CaptureActionSettings.defaults.entries.compactMap { $0.shortcut?.gesture }))
        var capture = CaptureActionSettings.defaults
        capture.entries[0].shortcut = .init(keyCode: 0, modifiers: CaptureShortcut.control | CaptureShortcut.option, keyLabel: "A")
        defaults.set(try capture.data(), forKey: CaptureShortcutModel.preferenceKey)
        defaults.set(try JSONEncoder().encode(LocalSearchShortcut.commandSpace), forKey: LocalSearchShortcut.key)
        defaults.set(try JSONEncoder().encode(MenuBarShortcuts.toggleBinding), forKey: CleanScreenShortcutModel.preferenceKey)
        XCTAssertTrue(reserved().isSuperset(of: capture.entries.compactMap { $0.shortcut?.gesture } + ["256:49"]))
        XCTAssertFalse(reserved().contains(search))
    }
}
