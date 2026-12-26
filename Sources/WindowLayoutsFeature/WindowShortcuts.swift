import Carbon
import Combine
import Foundation
import HotkeyCore
import ThermoL10n

/// One optional global shortcut per layout. Nothing is registered until the person records a shortcut
/// or asks for the suggested set, and nothing stays registered while the feature is off.
@MainActor final class WindowShortcuts: ObservableObject {
    static let preferenceKey = "dev.thermo.windowLayouts.shortcuts.v1"
    @Published private(set) var bindings: [WindowLayout: CleanScreenKeyBinding] = [:]
    /// Why a layout has no working shortcut, or why the last change to it was refused.
    @Published private(set) var issues: [WindowLayout: String] = [:]
    @Published private(set) var recording: WindowLayout?
    @Published private(set) var uncertain = false
    @Published private(set) var notice: String?

    private let backend: any CleanScreenHotkeyBackend
    private let reserved: ReservedShortcuts
    private let read: () -> Data?
    private let write: (Data?) -> Void
    private let action: (WindowLayout) -> Void
    private var leases: [WindowLayout: any CleanScreenHotkeyLease] = [:]
    private var retained: [any CleanScreenHotkeyLease] = []
    private var held: Set<WindowLayout> = []
    private(set) var active = false

    init(backend: any CleanScreenHotkeyBackend, reserved: ReservedShortcuts, read: @escaping () -> Data?, write: @escaping (Data?) -> Void,
         action: @escaping (WindowLayout) -> Void) {
        self.backend = backend; self.reserved = reserved; self.read = read; self.write = write; self.action = action
    }
    static func live(defaults: UserDefaults = .standard, action: @escaping (WindowLayout) -> Void) -> WindowShortcuts {
        .init(backend: CarbonCleanScreenHotkeys(), reserved: .live, read: { defaults.data(forKey: preferenceKey) }, write: { data in
            if let data { defaults.set(data, forKey: preferenceKey) } else { defaults.removeObject(forKey: preferenceKey) }
        }, action: action)
    }

    func isRegistered(_ layout: WindowLayout) -> Bool { leases[layout] != nil }

    // MARK: Lifetime

    func activate() {
        guard !active, !uncertain else { return }
        active = true; issues = [:]; notice = nil; bindings = [:]
        guard let data = read() else { return }
        guard data.count <= 16_384, let saved = try? JSONDecoder().decode([String: CleanScreenKeyBinding].self, from: data) else {
            notice = tr("The saved window shortcuts could not be read. Record them again."); return
        }
        for layout in WindowLayout.allCases {
            guard let key = saved[layout.rawValue], key.valid, !bindings.values.contains(where: { $0.sameGesture(key) }) else { continue }
            // Kept and shown even when it cannot be registered now, so the person sees what is wrong.
            bindings[layout] = key
            if let holder = reserved.holder(of: key) { issues[layout] = Self.taken(key, by: holder); continue }
            do { leases[layout] = try register(key, for: layout) } catch { issues[layout] = Self.unavailable(key) }
        }
    }
    /// The feature is off only once every shortcut was released.
    func deactivate() throws {
        active = false; recording = nil; held = []; notice = nil; issues = [:]
        let pending = Array(leases.values) + retained
        leases = [:]; retained = []; bindings = [:]
        for lease in pending { do { try lease.release() } catch { retained.append(lease) } }
        uncertain = !retained.isEmpty
        if uncertain { throw ReleaseFailure() }
    }
    struct ReleaseFailure: Error {}

    // MARK: Changes

    func beginRecording(_ layout: WindowLayout) {
        guard active, !uncertain else { return }
        recording = layout; notice = nil
    }
    func cancelRecording(_ layout: WindowLayout) { if recording == layout { recording = nil } }
    func record(_ key: CleanScreenKeyBinding, for layout: WindowLayout) {
        guard recording == layout else { return }
        guard key.valid else { issues[layout] = tr("Use at least two modifiers, including Command, Control or Option."); return }
        recording = nil
        if let refusal = assign(key, to: layout) { issues[layout] = refusal } else { save() }
    }
    func remove(_ layout: WindowLayout) {
        guard active, !uncertain else { return }
        if recording == layout { recording = nil }
        release(layout); bindings[layout] = nil; issues[layout] = nil; notice = uncertain ? Self.restartText : nil; save()
    }
    func removeAll() {
        guard active, !uncertain else { return }
        recording = nil
        for layout in Array(bindings.keys) { release(layout) }
        bindings = [:]; issues = [:]; notice = uncertain ? Self.restartText : nil; save()
    }
    /// Fills only the empty layouts and leaves out every combination that is already in use.
    func addSuggested() {
        guard active, !uncertain else { return }
        recording = nil
        var added = 0, skipped = 0
        for (layout, key) in Self.suggested where bindings[layout] == nil {
            if assign(key, to: layout) == nil { added += 1 } else { skipped += 1 }
        }
        save()
        notice = skipped == 0 ? tr("Shortcuts added: %1$@.", String(added)) : tr("Shortcuts added: %1$@. Left out because they are in use: %2$@.", String(added), String(skipped))
    }
    var canAddSuggested: Bool { active && !uncertain && Self.suggested.contains { bindings[$0.0] == nil } }

    static let suggested: [(WindowLayout, CleanScreenKeyBinding)] = {
        let base = UInt32(controlKey) | UInt32(optionKey), wide = base | UInt32(cmdKey)
        func key(_ code: Int, _ label: String, _ modifiers: UInt32 = base) -> CleanScreenKeyBinding { .init(keyCode: UInt32(code), modifiers: modifiers, keyLabel: label) }
        return [(.leftHalf, key(kVK_LeftArrow, "←")), (.rightHalf, key(kVK_RightArrow, "→")), (.topHalf, key(kVK_UpArrow, "↑")), (.bottomHalf, key(kVK_DownArrow, "↓")),
                (.topLeft, key(kVK_ANSI_U, "U")), (.topRight, key(kVK_ANSI_I, "I")), (.bottomLeft, key(kVK_ANSI_J, "J")), (.bottomRight, key(kVK_ANSI_K, "K")),
                (.leftThird, key(kVK_ANSI_D, "D")), (.centerThird, key(kVK_ANSI_F, "F")), (.rightThird, key(kVK_ANSI_G, "G")),
                (.leftTwoThirds, key(kVK_ANSI_E, "E")), (.rightTwoThirds, key(kVK_ANSI_T, "T")),
                (.maximize, key(kVK_Return, "↩")), (.center, key(kVK_ANSI_C, "C")), (.restore, key(kVK_Delete, "⌫")),
                (.nextDisplay, key(kVK_RightArrow, "→", wide)), (.previousDisplay, key(kVK_LeftArrow, "←", wide))]
    }()

    // MARK: Registration

    /// Returns why the shortcut was refused; the previous one is then kept.
    private func assign(_ key: CleanScreenKeyBinding, to layout: WindowLayout) -> String? {
        if let other = bindings.first(where: { $0.key != layout && $0.value.sameGesture(key) })?.key { return Self.taken(key, by: tr(other.title)) }
        if let holder = reserved.holder(of: key) { return Self.taken(key, by: holder) }
        if bindings[layout]?.sameGesture(key) == true, leases[layout] != nil { bindings[layout] = key; issues[layout] = nil; return nil }
        let next: any CleanScreenHotkeyLease
        do { next = try register(key, for: layout) } catch { return Self.unavailable(key) }
        release(layout)
        if uncertain {
            do { try next.release() } catch { retained.append(next) }
            bindings[layout] = nil; save(); notice = Self.restartText
            return Self.restartText
        }
        leases[layout] = next; bindings[layout] = key; issues[layout] = nil; held.remove(layout)
        return nil
    }
    private func register(_ key: CleanScreenKeyBinding, for layout: WindowLayout) throws -> any CleanScreenHotkeyLease {
        try backend.register(key) { [weak self] down in self?.receive(key, layout: layout, down: down) }
    }
    private func release(_ layout: WindowLayout) {
        held.remove(layout)
        guard let lease = leases.removeValue(forKey: layout) else { return }
        do { try lease.release() } catch { retained.append(lease); uncertain = true }
    }
    private func receive(_ key: CleanScreenKeyBinding, layout: WindowLayout, down: Bool) {
        guard active, !uncertain, bindings[layout]?.sameGesture(key) == true else { return }
        guard down else { held.remove(layout); return }
        guard held.insert(layout).inserted else { return }
        // A registered shortcut reaches this handler before the recorder button.
        if let recording { record(key, for: recording); return }
        action(layout)
    }
    private func save() {
        guard !bindings.isEmpty else { write(nil); return }
        write(try? JSONEncoder().encode(Dictionary(uniqueKeysWithValues: bindings.map { ($0.key.rawValue, $0.value) })))
    }

    private static var restartText: String { tr("Shortcut release was not confirmed. Restart Thermo before changing shortcuts.") }
    private static func taken(_ key: CleanScreenKeyBinding, by holder: String) -> String { tr("%1$@ is already used by %2$@.", key.label, holder) }
    private static func unavailable(_ key: CleanScreenKeyBinding) -> String { tr("%1$@ could not be registered. Another app may be using it.", key.label) }
}
