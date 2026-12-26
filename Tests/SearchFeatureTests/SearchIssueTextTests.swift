import ThermoL10n
import XCTest
@testable import SearchFeature

final class SearchIssueTextTests: XCTestCase {
    func testMessagesFollowTheInterfaceLanguageAndKeepThePath() {
        let saved = L10n.override
        defer { L10n.override = saved }
        L10n.override = .simplifiedChinese
        XCTAssertEqual(SearchIssueText.text("Could not read /Volumes/Work/a"), "无法读取 /Volumes/Work/a")
        XCTAssertEqual(SearchIssueText.text("Could not inspect /Volumes/Work/a"), "无法读取 /Volumes/Work/a")
        XCTAssertEqual(SearchIssueText.text("Search folder is unavailable: /Volumes/Work"), "搜索文件夹不可用：/Volumes/Work")
        XCTAssertEqual(SearchIssueText.text("Use an alias of at most 80 characters."), "别名最多 80 个字符。")
        XCTAssertEqual(SearchIssueText.text("database disk image is malformed"), "database disk image is malformed")
        L10n.override = .english
        XCTAssertEqual(SearchIssueText.text("Could not read /Volumes/Work/a"), "Could not read /Volumes/Work/a")
    }
}
