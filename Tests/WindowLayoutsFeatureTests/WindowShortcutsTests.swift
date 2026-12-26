import Carbon
import HotkeyCore
import XCTest
@testable import WindowLayoutsFeature

@MainActor final class FakeHotkeys: CleanScreenHotkeyBackend {
    struct Refused: Error {}
    final class Lease: CleanScreenHotkeyLease {
        let end: () throws -> Void
        init(_ end: @escaping () throws -> Void) { self.end = end }
        func release() throws { try end() }
    }
    var active: [(key: CleanScreenKeyBinding, event: (Bool) -> Void)] = []
    var takenElsewhere: [CleanScreenKeyBinding] = []
    var refusesRelease = false
    func register(_ binding: CleanScreenKeyBinding, event: @escaping (Bool) -> Void) throws -> CleanScreenHotkeyLease {
        guard !(takenElsewhere + active.map(\.key)).contains(where: { $0.sameGesture(binding) }) else { throw Refused() }
        active.append((binding, event))
        return Lease { [weak self] in
            if self?.refusesRelease == true { throw Refused() }
            self?.active.removeAll { $0.key.sameGesture(binding) }
        }
    }
    func press(_ key: CleanScreenKeyBinding) { active.first { $0.key.sameGesture(key) }?.event(true) }
    func lift(_ key: CleanScreenKeyBinding) { active.first { $0.key.sameGesture(key) }?.event(false) }
}

@MainActor final class WindowShortcutsTests: XCTestCase {
    private let base = UInt32(controlKey) | UInt32(optionKey)
    private func key(_ code: Int, _ label: String = "X", _ modifiers: UInt32? = nil) -> CleanScreenKeyBinding { .init(keyCode: UInt32(code), modifiers: modifiers ?? base, keyLabel: label) }
    private var saved: Data?
    private var ran: [WindowLayout] = []
    private func shortcuts(_ backend: FakeHotkeys, thermo: [ReservedShortcuts.Entry] = [], system: [ReservedShortcuts.Entry] = [], voiceOver: Bool = false) -> WindowShortcuts {
        .init(backend: backend, reserved: .init(thermo: { thermo }, system: { system }, voiceOver: { voiceOver }),
              read: { self.saved }, write: { self.saved = $0 }, action: { self.ran.append($0) })
    }

    func testNothingIsRegisteredUntilAShortcutIsRecordedAndOffReleasesIt() throws {
        let backend = FakeHotkeys(), model = shortcuts(backend), left = key(kVK_LeftArrow, "←")
        model.beginRecording(.leftHalf); XCTAssertNil(model.recording, "off")
        model.activate(); XCTAssertTrue(backend.active.isEmpty); XCTAssertNil(saved)
        model.beginRecording(.leftHalf); model.record(left, for: .leftHalf)
        XCTAssertNil(model.recording); XCTAssertEqual(model.bindings[.leftHalf], left); XCTAssertTrue(model.isRegistered(.leftHalf))
        backend.press(left); backend.press(left); backend.lift(left); backend.press(left)
        XCTAssertEqual(ran, [.leftHalf, .leftHalf], "one action per press")
        try model.deactivate(); XCTAssertTrue(backend.active.isEmpty)
        let next = shortcuts(backend); next.activate()
        XCTAssertEqual(next.bindings, [.leftHalf: left]); XCTAssertEqual(backend.active.count, 1)
        next.remove(.leftHalf); XCTAssertTrue(backend.active.isEmpty); XCTAssertNil(saved)
    }
    func testConflictsAreNamedAndThePreviousShortcutIsKept() {
        let backend = FakeHotkeys(), h = key(kVK_ANSI_H, "H"), c = key(kVK_ANSI_C, "C"), m = key(kVK_ANSI_M, "M"), o = key(kVK_ANSI_O, "O")
        let model = shortcuts(backend, thermo: [.init(keyCode: h.keyCode, modifiers: h.modifiers, holder: "Manage")],
                              system: [.init(keyCode: m.keyCode, modifiers: m.modifiers, holder: "macOS")])
        backend.takenElsewhere = [o]
        model.activate()
        model.beginRecording(.center); model.record(c, for: .center)
        for (refused, holder) in [(h, "Manage"), (m, "macOS")] {
            model.beginRecording(.center); model.record(refused, for: .center)
            XCTAssertTrue(model.issues[.center]?.contains(holder) == true); XCTAssertEqual(model.bindings[.center], c)
        }
        model.beginRecording(.center); model.record(o, for: .center)
        XCTAssertNotNil(model.issues[.center]); XCTAssertEqual(model.bindings[.center], c)
        // Another layout's shortcut arrives through its registration, not through the recorder.
        model.beginRecording(.maximize); backend.press(c)
        XCTAssertNil(model.recording); XCTAssertNotNil(model.issues[.maximize]); XCTAssertNil(model.bindings[.maximize])
        XCTAssertTrue(ran.isEmpty); XCTAssertEqual(backend.active.count, 1)
        model.beginRecording(.maximize); model.record(key(kVK_ANSI_A, "A", UInt32(cmdKey)), for: .maximize)
        XCTAssertEqual(model.recording, .maximize, "a single modifier is refused and recording goes on")
        model.cancelRecording(.maximize); XCTAssertNil(model.recording)
    }
    func testASavedShortcutTakenLaterIsShownButNotRegistered() throws {
        let h = key(kVK_ANSI_H, "H")
        saved = try JSONEncoder().encode(["center": h, "unknown": key(kVK_ANSI_Z)])
        let backend = FakeHotkeys(), model = shortcuts(backend, thermo: [.init(keyCode: h.keyCode, modifiers: h.modifiers, holder: "Manage")])
        model.activate()
        XCTAssertEqual(model.bindings, [.center: h]); XCTAssertFalse(model.isRegistered(.center)); XCTAssertNotNil(model.issues[.center])
        XCTAssertTrue(backend.active.isEmpty)
        saved = Data("broken".utf8)
        let broken = shortcuts(backend); broken.activate(); XCTAssertNotNil(broken.notice); XCTAssertTrue(broken.bindings.isEmpty)
    }
    func testSuggestedShortcutsFillOnlyFreeOnes() {
        let backend = FakeHotkeys(), c = key(kVK_ANSI_C, "C"), own = key(kVK_ANSI_9, "9")
        let model = shortcuts(backend, system: [.init(keyCode: c.keyCode, modifiers: c.modifiers, holder: "macOS")])
        model.activate()
        model.beginRecording(.leftHalf); model.record(own, for: .leftHalf)
        model.addSuggested()
        XCTAssertEqual(model.bindings[.leftHalf], own); XCTAssertNil(model.bindings[.center])
        XCTAssertEqual(model.bindings.count, WindowShortcuts.suggested.count - 1); XCTAssertNotNil(model.notice)
        XCTAssertTrue(model.issues.isEmpty)
        model.removeAll(); XCTAssertTrue(backend.active.isEmpty); XCTAssertNil(saved)
        let gestures = WindowShortcuts.suggested.map { "\($0.1.modifiers):\($0.1.keyCode)" }
        XCTAssertEqual(Set(gestures).count, gestures.count); XCTAssertTrue(WindowShortcuts.suggested.allSatisfy { $0.1.valid })
        XCTAssertEqual(Set(WindowShortcuts.suggested.map(\.0)).count, WindowShortcuts.suggested.count)
    }
    func testVoiceOverKeepsItsModifiers() {
        let backend = FakeHotkeys(), model = shortcuts(backend, voiceOver: true)
        model.activate(); model.addSuggested(); XCTAssertTrue(backend.active.isEmpty)
        model.beginRecording(.maximize); model.record(key(kVK_Return, "↩", UInt32(cmdKey) | UInt32(optionKey)), for: .maximize)
        XCTAssertTrue(model.isRegistered(.maximize))
    }
    func testAnUnconfirmedReleaseStopsFurtherChangesAndRefusesToSwitchOff() {
        let backend = FakeHotkeys(), model = shortcuts(backend), c = key(kVK_ANSI_C, "C")
        model.activate(); model.beginRecording(.center); model.record(c, for: .center)
        backend.refusesRelease = true
        XCTAssertThrowsError(try model.deactivate()); XCTAssertTrue(model.uncertain)
        backend.press(c); XCTAssertTrue(ran.isEmpty, "a stopped feature never acts")
        backend.refusesRelease = false
        XCTAssertNoThrow(try model.deactivate()); XCTAssertFalse(model.uncertain); XCTAssertTrue(backend.active.isEmpty)
    }

    // MARK: Reserved shortcuts

    func testOtherThermoShortcutsAreReadFromTheirSavedChoices() throws {
        let name = "thermo-window-shortcuts-" + UUID().uuidString, defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        func has(_ key: CleanScreenKeyBinding) -> Bool { ReservedShortcuts.thermoShortcuts(defaults).contains { $0.keyCode == key.keyCode && $0.modifiers == key.modifiers } }
        let space = key(kVK_Space, "Space", UInt32(optionKey)), clean = key(kVK_ANSI_L, "L"), shot = key(kVK_ANSI_S, "S")
        XCTAssertTrue(has(key(kVK_ANSI_H, "H"))); XCTAssertTrue(has(space)); XCTAssertFalse(has(clean))
        defaults.set(try JSONEncoder().encode(clean), forKey: "dev.thermo.cleanScreen.shortcut")
        defaults.set(true, forKey: "dev.thermo.search.shortcut.disabled")
        defaults.set(Data(#"{"version":1,"shortcutsEnabled":true,"entries":[{"id":"x","action":"screenshot","scope":"global","shortcut":{"keyCode":1,"modifiers":6144,"keyLabel":"S"}},{"scope":"pin","shortcut":{"keyCode":2,"modifiers":6144,"keyLabel":"D"}},{"scope":"global"}]}"#.utf8), forKey: "dev.thermo.capture.actions.v1")
        XCTAssertTrue(has(clean)); XCTAssertFalse(has(space)); XCTAssertTrue(has(shot)); XCTAssertFalse(has(key(kVK_ANSI_D, "D")))
    }
    func testSystemTableCountsOnlyEnabledShortcutsAndIgnoresTheFnBit() {
        func row(_ code: Int, _ modifiers: Int, _ enabled: Bool) -> [String: Any] {
            [kHISymbolicHotKeyCode as String: code, kHISymbolicHotKeyModifiers as String: modifiers, kHISymbolicHotKeyEnabled as String: enabled]
        }
        let fn = 1 << 17
        let entries = ReservedShortcuts.systemEntries([row(kVK_LeftArrow, controlKey | shiftKey | fn, true), row(kVK_ANSI_D, cmdKey | optionKey, false), row(65535, 0, true)])
        XCTAssertEqual(entries.count, ReservedShortcuts.fixedSystem.count + 1)
        XCTAssertEqual(entries.last, .init(keyCode: UInt32(kVK_LeftArrow), modifiers: UInt32(controlKey | shiftKey), holder: "macOS"))
        XCTAssertTrue(entries.contains { $0.keyCode == UInt32(kVK_ANSI_Q) && $0.modifiers == UInt32(cmdKey | controlKey) })
    }
}
