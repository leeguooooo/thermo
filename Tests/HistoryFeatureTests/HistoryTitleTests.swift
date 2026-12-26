import AgentCore
import CleanKit
import ThermoL10n
import XCTest

final class HistoryTitleTests: XCTestCase {
    /// An action without a title falls back to its raw names ("memory · relief"), which History once showed.
    func testRecordedActionsReadAsSentences() {
        let recorded = [("memory", "relief"), ("memory", "tools"), ("pulse", "restart-service"), ("modules", "uninstall"),
                        ("battery", "charging-recovery"), ("battery", "charging-limit80"), ("battery", "charging-full")]
        let saved = L10n.override
        defer { L10n.override = saved }
        for language in [Language.english, .simplifiedChinese] {
            L10n.override = language
            for (feature, action) in recorded {
                let title = OperationRecord(feature: feature, action: action, items: []).title
                XCTAssertFalse(title.contains(" · "), "\(feature) \(action): \(title)")
            }
        }
    }
}
