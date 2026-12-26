import CloudDriveKit
import ThermoL10n
import VideoKit
import XCTest
@testable import DownloadFeature

final class YunXErrorTextTests: XCTestCase {
    private func hasChinese(_ text: String) -> Bool { text.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) } }

    func testFailuresFollowTheInterfaceLanguage() {
        let saved = L10n.override
        defer { L10n.override = saved }
        L10n.override = .english
        let failures: [any Error] = [VideoParseException(.blocked, ""), VideoParseException(.notFound, ""), VideoParseException(.network, ""),
                                     VideoParseException(.unsupported, ""), VideoParseException(.unknown, ""),
                                     DriveError.loginRequired, DriveError.invalidShareLink, DriveError.transport(code: -1009),
                                     DriveError.insufficientSpace(required: 2_000_000, available: 1_000)]
        for failure in failures {
            let text = YunXErrorText.text(failure)
            XCTAssertFalse(text.isEmpty); XCTAssertFalse(hasChinese(text), text)
        }
        L10n.override = .simplifiedChinese
        XCTAssertEqual(YunXErrorText.text(VideoParseException(.blocked, "")), VideoParseException(.blocked, "").userMessage)
    }

    func testTheServiceMessageIsKeptAsDetail() {
        let saved = L10n.override
        defer { L10n.override = saved }
        L10n.override = .english
        XCTAssertTrue(YunXErrorText.text(DriveError.api(message: "quota 31045", code: 7)).hasSuffix("\nquota 31045"))
    }
}
