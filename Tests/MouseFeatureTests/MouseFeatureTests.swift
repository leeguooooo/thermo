import XCTest
import CoreGraphics
import ModuleKit
import NativeFeatureAPI
@testable import MouseFeature

final class MouseFeatureTests: XCTestCase {
    func testOptInAndSmallestMask() {
        XCTAssertFalse(BuiltinModuleManifests.mouse.enabledByDefault)
        XCTAssertEqual(BuiltinModuleManifests.all.filter { $0.id == "dev.thermo.mouse" }.count, 1)
        var rules = PointerRules()
        XCTAssertEqual(rules.mask, 0)
        rules.reverseTrackpad = true
        XCTAssertEqual(rules.mask, 1 << CGEventType.scrollWheel.rawValue)
        rules.profiles["one"] = PointerProfile(fourth: .back)
        for type in [CGEventType.otherMouseDown, .otherMouseUp, .otherMouseDragged] {
            XCTAssertNotEqual(rules.mask & (1 << type.rawValue), 0)
        }
        XCTAssertEqual(rules.mask & (1 << CGEventType.mouseMoved.rawValue), 0)
        rules.profiles["two"] = PointerProfile(speed: 1.2)
        for type in [CGEventType.mouseMoved, .leftMouseDragged, .rightMouseDragged] {
            XCTAssertNotEqual(rules.mask & (1 << type.rawValue), 0)
        }
        for type in [CGEventType.leftMouseDown, .rightMouseDown, .keyDown, .keyUp, .flagsChanged] {
            XCTAssertEqual(rules.mask & (1 << type.rawValue), 0)
        }
    }

    func testDeviceAttributionExpiresAndCompetingDevicesPassThrough() {
        var window = ReportWindow()
        XCTAssertNil(window.device(at: 0))
        window.record("a", at: 5)
        XCTAssertNil(window.device(at: 4))
        XCTAssertEqual(window.device(at: 6), "a")
        window.record("b", at: 8)
        XCTAssertNil(window.device(at: 8))
        window.record("b", at: 25_000_009)
        XCTAssertEqual(window.device(at: 25_000_010), "b")
        XCTAssertNil(window.device(at: 51_000_000))
    }

    func testFractionalSpeedAndIndependentDevices() {
        var motion = PointerMotion()
        let slow = PointerProfile(speed: 0.25)
        let step = CGVector(dx: 1, dy: -1)
        let values = (0..<100).compactMap { _ in motion.adjusted(id: "a", profile: slow, system: step, raw: .zero) }
        XCTAssertEqual(values.reduce(0) { $0 + $1.dx }, 25)
        XCTAssertEqual(values.reduce(0) { $0 + $1.dy }, -25)
        _ = motion.adjusted(id: "a", profile: slow, system: step, raw: .zero)
        XCTAssertEqual(motion.adjusted(id: "b", profile: slow, system: step, raw: .zero), .zero)
    }

    func testAccelerationAndSafeFallback() {
        var motion = PointerMotion()
        let normal = CGVector(dx: 8, dy: -6), raw = CGVector(dx: 3, dy: -2)
        func run(_ profile: PointerProfile, _ input: CGVector) -> CGVector? {
            motion.adjusted(id: "mouse", profile: profile, system: normal, raw: input)
        }
        XCTAssertNil(run(.init(), raw))
        XCTAssertEqual(run(.init(speed: 2), raw), CGVector(dx: 16, dy: -12))
        XCTAssertEqual(run(.init(speed: 2, linear: true), raw), CGVector(dx: 6, dy: -4))
        XCTAssertNil(run(.init(linear: true), .zero))
        XCTAssertNil(run(.init(speed: .infinity), raw))
        XCTAssertNil(run(.init(linear: true), CGVector(dx: 500, dy: 0)))
    }

    func testButtonPairAndDragAreConsumedOnlyAfterSuccess() {
        let p = PointerProfile(fourth: .back, fifth: .forward)
        XCTAssertEqual(p.action(3).shortcut?.0, 33)
        XCTAssertEqual(p.action(4).shortcut?.0, 30)
        XCTAssertEqual(SideAction.missionControl.shortcut?.1, .maskControl)
        var pair = ButtonSequence()
        var actions = 0
        func input(_ type: CGEventType, _ n: Int64, _ ok: Bool = true) -> Bool {
            pair.handle(type, number: n, action: p.action(n)) { _ in actions += 1; return ok }
        }
        XCTAssertFalse(input(.otherMouseDown, 2))
        XCTAssertFalse(input(.otherMouseUp, 3))
        XCTAssertTrue(input(.otherMouseDown, 3))
        XCTAssertTrue(input(.otherMouseDown, 3))
        XCTAssertTrue(input(.otherMouseDragged, 3))
        XCTAssertTrue(input(.otherMouseUp, 3))
        XCTAssertFalse(input(.otherMouseUp, 3))
        XCTAssertEqual(actions, 1)
        XCTAssertFalse(input(.otherMouseDown, 4, false))
        XCTAssertFalse(input(.otherMouseUp, 4))
    }

    func testIndependentDirectionsAndAmbiguousInput() {
        for mouse in [true, false] {
            for pad in [true, false] {
                let rules = PointerRules(reverseMouse: mouse, reverseTrackpad: pad)
                XCTAssertEqual(rules.reverses(trackpad: false), mouse)
                XCTAssertEqual(rules.reverses(trackpad: true), pad)
                XCTAssertFalse(rules.reverses(trackpad: nil))
            }
        }
        XCTAssertNil(Wheel.trackpad(known: nil, continuous: true, phased: false, competing: false))
        XCTAssertNil(Wheel.trackpad(known: nil, continuous: false, phased: false, competing: true))
        XCTAssertEqual(Wheel.trackpad(known: nil, continuous: false, phased: false, competing: false), false)
        XCTAssertEqual(Wheel.trackpad(known: nil, continuous: true, phased: true, competing: false), true)
        XCTAssertEqual(Wheel.trackpad(known: false, continuous: true, phased: true, competing: false), false)
    }

    func testStaleMotionCannotWarpCursor() {
        XCTAssertTrue(PointerMotion.recent(10, now: 10))
        XCTAssertFalse(PointerMotion.recent(10, now: 9))
        XCTAssertFalse(PointerMotion.recent(10, now: 50_000_011))
    }

    func testWheelReversesBothAxesAndPreservesPhase() throws {
        let e = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                      wheel1: 15, wheel2: -3, wheel3: 0))
        e.setIntegerValueField(.scrollWheelEventScrollPhase, value: 2)
        e.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: 1.25)
        let integerFields: [CGEventField] = [
            .scrollWheelEventDeltaAxis1, .scrollWheelEventDeltaAxis2,
            .scrollWheelEventPointDeltaAxis1, .scrollWheelEventPointDeltaAxis2
        ]
        let preciseFields: [CGEventField] = [
            .scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis2,
            .scrollWheelEventAcceleratedDeltaAxis1, .scrollWheelEventAcceleratedDeltaAxis2,
            .scrollWheelEventRawDeltaAxis1, .scrollWheelEventRawDeltaAxis2
        ]
        let before = integerFields.map { e.getIntegerValueField($0) }
        let precise = preciseFields.map { e.getDoubleValueField($0) }
        Wheel.reverse(e)
        XCTAssertEqual(e.getIntegerValueField(.scrollWheelEventScrollPhase), 2)
        XCTAssertEqual(integerFields.map { e.getIntegerValueField($0) }, before.map { -$0 })
        XCTAssertEqual(preciseFields.map { e.getDoubleValueField($0) }, precise.map { -$0 })
        Wheel.reverse(e)
        XCTAssertEqual(e.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1), 1.25)
    }

    @MainActor func testNoAccessNoTapResetAndRevoke() async throws {
        let name = "test.thermo.mouse." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var enabled = true, checked = 0
        let availability = FeatureAvailability { enabled }
        let session = MouseSession(availability, preferences: defaults) { checked += 1; return false }
        session.start()
        XCTAssertEqual(checked, 0)
        session.draft.reverseMouse = true
        XCTAssertEqual(checked, 0)
        session.apply()
        XCTAssertEqual(session.state, .needsAccess)
        XCTAssertFalse(session.status.sampling)
        let restored = MouseSession(availability, preferences: defaults) { false }
        XCTAssertTrue(restored.saved.reverseMouse)
        restored.reset()
        XCTAssertEqual(restored.saved.mask, 0)
        enabled = false
        restored.draft.reverseTrackpad = true
        restored.apply()
        XCTAssertEqual(restored.saved.mask, 0)
        let drain = try session.prepareStop()
        await drain.finish()
        XCTAssertEqual(session.state, .idle)
    }
}
