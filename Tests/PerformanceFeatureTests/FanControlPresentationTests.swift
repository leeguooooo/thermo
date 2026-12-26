import XCTest
import ThermoKit
import ThermoL10n
@testable import PerformanceFeature

final class FanControlPresentationTests: XCTestCase {
    func testMissingModeErrorHasReadableSummaryWithoutHidingOtherFailures() {
        let raw = "automatic control unconfirmed: fan 0: no automatic-control readback key"
        XCTAssertEqual(FanControlPresentation.errorText(raw), tr("Fan control could not be verified on this Mac. Open fan settings for details."))
        XCTAssertEqual(FanControlPresentation.errorText("write failed"), "write failed")
    }
    func testCurveErrorsAreShownInTheChosenLanguage() {
        L10n.override = .simplifiedChinese
        defer { L10n.override = nil }
        func message(_ text: String) -> String? {
            do { _ = try FanCurve(parsing: text); return nil } catch { return FanControlPresentation.curveErrorText(error) }
        }
        XCTAssertNil(message("50:min,70:3000"))
        XCTAssertEqual(message("50:min,hot")?.contains("“hot”无法使用"), true)
        XCTAssertEqual(message("50:min,hot")?.contains("invalid curve"), false)
        XCTAssertEqual(message(""), tr("Enter TEMP:RPM points from cool to hot, such as 50:min,70:3000,85:max."))
    }
    func testUnknownControlDoesNotSelectAutomaticAndExplicitRequestsRemainVisible() {
        func selected(_ state: FanControlState?, available: Bool = true, policies: [Int: FanPolicy] = [:], pending: [Int: FanPolicy] = [:]) -> FanPolicy? {
            FanControlPresentation.selectedPolicy(fan: 0, available: available, policies: policies, pending: pending, state: state)
        }
        XCTAssertNil(selected(nil))
        XCTAssertNil(selected(.init(policies: [:])))
        var automatic = FanControlState(policies: [:], observations: [0: .init(mode: .automatic)])
        XCTAssertEqual(selected(automatic), .auto)
        XCTAssertNil(selected(automatic, available: false))
        automatic.failure = "no readback"
        XCTAssertNil(selected(automatic))
        XCTAssertEqual(selected(automatic, policies: [0: .fixed(rpm: 6000)]), .fixed(rpm: 6000))
        XCTAssertEqual(selected(nil, available: false, pending: [0: .auto]), .auto)
        XCTAssertNil(selected(.init(policies: [:], observations: [0: .init(mode: .manual, target: 6000)])))
    }

    func testSpeedSummaryDistinguishesFanlessUnknownAndPartiallyMeasuredMaximum() {
        let unknown = FanReading(id: 0, name: "Missing", rpm: nil, min: nil, max: nil, target: nil, manual: nil)
        let known = FanReading(id: 1, name: "Known", rpm: 2000, min: 1200, max: 6000, target: nil, manual: false)
        XCTAssertNil(FanControlPresentation.speedSummary([]))
        XCTAssertNil(FanControlPresentation.speedSummary([unknown]), "an unreadable fan shows nothing in the sidebar")
        XCTAssertEqual(FanControlPresentation.speedSummary([known]), tr("%1$@ rpm", "2000"))
        XCTAssertEqual(FanControlPresentation.speedSummary([unknown, known]), "≥ " + tr("%1$@ rpm", "2000"))
    }
    func testInvalidSpeedsStayUnknownInFanCardsAndMenuSummaries() {
        for invalid in [Double.nan, .infinity, -1] {
            let fan = FanReading(id: 0, name: "Fixture", rpm: invalid, min: 0, max: 5000, target: nil, manual: false)
            XCTAssertNil(fan.reportedRPM)
            XCTAssertNil(FanControlPresentation.speedSummary([fan]))
            XCTAssertEqual(FanControlPresentation.rpm(invalid), tr("unknown"))
        }
    }

    func testZeroBelowTheFanMinimumIsNotAReadingYet() {
        // The SMC answers 0 rpm until its first real poll; a fan with a 1200 rpm floor cannot be at 0.
        let unread = FanReading(id: 0, name: "Left", rpm: 0, min: 1200, max: 6000, target: nil, manual: false)
        XCTAssertNil(unread.reportedRPM)
        XCTAssertNil(FanControlPresentation.speedSummary([unread]))
        // A fan that can legitimately stop (minimum 0) keeps its 0.
        let stopped = FanReading(id: 1, name: "Idle", rpm: 0, min: 0, max: 5000, target: nil, manual: false)
        XCTAssertEqual(stopped.reportedRPM, 0)
        let spinning = FanReading(id: 2, name: "Right", rpm: 2400, min: 1200, max: 6000, target: nil, manual: false)
        XCTAssertEqual(spinning.reportedRPM, 2400)
    }

    func testLastingZeroIsAStoppedFan() {
        // Apple silicon fans stop while cool although they report a spinning minimum (M5: 2317 rpm).
        let idle = FanReading(id: 0, name: "Fan", rpm: 0, min: 2317, max: 6550, target: nil, manual: false)
        XCTAssertNil(idle.reportedRPM(stopped: []), "one zero may still be the SMC's launch value")
        XCTAssertEqual(idle.reportedRPM(stopped: [0]), 0)
        XCTAssertEqual(FanControlPresentation.speedSummary([idle], stopped: [0]), tr("%1$@ rpm", "0"))
        XCTAssertTrue(FanControlPresentation.allStopped([idle], stopped: [0]))
        XCTAssertFalse(FanControlPresentation.allStopped([idle], stopped: []))


    }

    func testPendingAndLegacyHelpersNeverRenderManualConfirmation() {
        let pending = FanControlState(policies: [0: .fixed(rpm: 3000)])
        XCTAssertEqual(FanControlPresentation.observation(pending, fan: 0), tr("Waiting for hardware verification"))
        let legacy = FanControlState(policies: pending.policies, observationsSupported: false)
        XCTAssertEqual(FanControlPresentation.observation(legacy, fan: 0), tr("Hardware verification unavailable"))
        XCTAssertEqual(FanControlPresentation.observation(nil, fan: 0), tr("Hardware verification unavailable"))
    }

    func testAutomaticFallbackAndFaultAreShownAlongsideDifferentDesiredPolicy() {
        var state = FanControlState(policies: [0: .curve(.quiet)], observations: [0: .init(mode: .automatic)])
        XCTAssertEqual(FanControlPresentation.observation(state, fan: 0), tr("Last register check: automatic control"))
        state.suspended = true
        XCTAssertEqual(FanControlPresentation.observation(state, fan: 0), tr("Manual policies suspended for thermal safety"))
        state.suspensionReason = .temperatureUnavailable
        XCTAssertEqual(FanControlPresentation.observation(state, fan: 0), tr("Temperature readings were lost; waiting for stable safe readings"))
        state.failure = "policy was not saved"
        XCTAssertEqual(FanControlPresentation.observation(state, fan: 0), tr("Control error: %1$@", "policy was not saved"))
    }
}
