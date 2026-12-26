import CloudDriveKit
import DownloadKit
import CleanKit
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

    /// The transfer engine words its errors for logs; neither language may show those on the page.
    func testTransferFailuresAreWordedForTheUser() {
        let saved = L10n.override
        defer { L10n.override = saved }
        let failures: [any Error] = [DownloadError.linkExpired, DownloadError.linkRequired, DownloadError.htmlResponse, DownloadError.httpStatus(403),
                                     DownloadError.retriesExhausted(attempts: 5, lastError: "x"), DownloadError.remoteChanged,
                                     DownloadError.sizeMismatch(expected: 2, actual: 1), DownloadError.contentRangeMismatch, DownloadError.io("x"),
                                     DownloadError.stateCorrupt("x"), DownloadError.unsupportedURL("x"), DownloadError.diskFull,
                                     HlsError.httpStatus(500), HlsError.insecureURL, HlsError.unsupportedPlaylist, HlsError.emptySegment,
                                     HlsError.limitExceeded("x"), CocoaError(.fileWriteOutOfSpace)]
        for failure in failures {
            L10n.override = .english
            let english = YunXErrorText.text(failure)
            XCTAssertFalse(english.isEmpty); XCTAssertFalse(hasChinese(english), english)
            XCTAssertNotEqual(english, failure.localizedDescription)
            L10n.override = .simplifiedChinese
            XCTAssertTrue(hasChinese(YunXErrorText.text(failure)), "\(failure)")
        }
        for language in [Language.english, .simplifiedChinese] {
            L10n.override = language
            XCTAssertEqual(YunXJobRow.explain(YunXErrorText.text(DownloadError.diskFull), held: 5_000_000),
                           tr("The disk is full, so it could not be saved. The downloaded parts still take %1$@; remove them to get the space back.", ByteFormat.string(5_000_000)))
        }
    }

    func testTheServiceMessageIsKeptAsDetail() {
        let saved = L10n.override
        defer { L10n.override = saved }
        L10n.override = .english
        XCTAssertTrue(YunXErrorText.text(DriveError.api(message: "quota 31045", code: 7)).hasSuffix("\nquota 31045"))
    }
}
