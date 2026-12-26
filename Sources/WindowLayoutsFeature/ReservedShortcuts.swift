import AppKit
import Carbon
import HotkeyCore
import ModuleKit
import ThermoL10n

/// Shortcuts a layout may not take: those of Thermo's other features, even while they are off or not
/// registered, and those macOS itself has switched on.
struct ReservedShortcuts {
    struct Entry: Equatable {
        var keyCode: UInt32
        var modifiers: UInt32
        /// Shown to the person, already translated.
        var holder: String
    }
    var thermo: () -> [Entry]
    var system: () -> [Entry]
    var voiceOver: () -> Bool

    func holder(of binding: CleanScreenKeyBinding) -> String? {
        // VoiceOver takes every combination that holds both Control and Option.
        let both = UInt32(controlKey) | UInt32(optionKey)
        if binding.modifiers & both == both, voiceOver() { return "VoiceOver" }
        return (thermo() + system()).first { $0.keyCode == binding.keyCode && $0.modifiers == binding.modifiers }?.holder
    }

    @MainActor static let live = ReservedShortcuts(thermo: { thermoShortcuts(.standard) }, system: { systemShortcuts() },
                                                   voiceOver: { NSWorkspace.shared.isVoiceOverEnabled })

    // MARK: Thermo

    private struct CaptureSettings: Decodable {
        struct Entry: Decodable { var scope: String?; var shortcut: CleanScreenKeyBinding? }
        var entries: [Entry]
    }
    /// Features keep their models private, so this reads the same saved choices they do.
    static func thermoShortcuts(_ defaults: UserDefaults) -> [Entry] {
        func entry(_ key: CleanScreenKeyBinding, _ module: ModuleManifest) -> Entry { .init(keyCode: key.keyCode, modifiers: key.modifiers, holder: tr(module.name)) }
        func saved(_ key: String) -> CleanScreenKeyBinding? { defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(CleanScreenKeyBinding.self, from: $0) } }
        let control = UInt32(controlKey), option = UInt32(optionKey), shift = UInt32(shiftKey), command = UInt32(cmdKey)
        var result = [control | option, control | option | shift].map {
            entry(.init(keyCode: UInt32(kVK_ANSI_H), modifiers: $0, keyLabel: "H"), BuiltinModuleManifests.menuBar)
        }
        if let key = saved("dev.thermo.cleanScreen.shortcut") { result.append(entry(key, BuiltinModuleManifests.cleanScreen)) }
        if !defaults.bool(forKey: "dev.thermo.search.shortcut.disabled") {
            result.append(entry(saved("dev.thermo.search.shortcut") ?? .init(keyCode: UInt32(kVK_Space), modifiers: option, keyLabel: "Space"), BuiltinModuleManifests.search))
        }
        if let data = defaults.data(forKey: "dev.thermo.capture.actions.v1"), let settings = try? JSONDecoder().decode(CaptureSettings.self, from: data) {
            result += settings.entries.filter { $0.scope == "global" }.compactMap(\.shortcut).map { entry($0, BuiltinModuleManifests.capture) }
        } else {
            result += [(kVK_ANSI_3, "3"), (kVK_ANSI_4, "4")].map {
                entry(.init(keyCode: UInt32($0.0), modifiers: command | option, keyLabel: $0.1), BuiltinModuleManifests.capture)
            }
        }
        return result
    }

    // MARK: macOS

    /// In every app but not in the system's shortcut table: log out, lock, full screen, emoji, hide others.
    static let fixedSystem: [(key: Int, modifiers: Int)] = [
        (kVK_ANSI_Q, cmdKey | shiftKey), (kVK_ANSI_Q, cmdKey | shiftKey | optionKey), (kVK_ANSI_Q, cmdKey | controlKey),
        (kVK_ANSI_F, cmdKey | controlKey), (kVK_Space, cmdKey | controlKey), (kVK_ANSI_H, cmdKey | optionKey),
    ]
    static func systemShortcuts() -> [Entry] {
        var table: Unmanaged<CFArray>?
        let status = CopySymbolicHotKeys(&table)
        let listed = table?.takeRetainedValue() as? [[String: Any]] ?? []
        return systemEntries(status == noErr ? listed : [])
    }
    static func systemEntries(_ table: [[String: Any]]) -> [Entry] {
        let holder = "macOS"
        return fixedSystem.map { .init(keyCode: UInt32($0.key), modifiers: UInt32($0.modifiers), holder: holder) } + table.compactMap { row in
            guard (row[kHISymbolicHotKeyEnabled as String] as? NSNumber)?.boolValue == true,
                  let code = (row[kHISymbolicHotKeyCode as String] as? NSNumber)?.intValue, (0..<128).contains(code),
                  let modifiers = (row[kHISymbolicHotKeyModifiers as String] as? NSNumber)?.uint32Value else { return nil }
            // The Fn bit comes with every arrow and function key, so it does not tell shortcuts apart.
            return .init(keyCode: UInt32(code), modifiers: modifiers & CleanScreenKeyBinding.allowed, holder: holder)
        }
    }
}
