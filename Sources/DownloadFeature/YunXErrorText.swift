import CloudDriveKit
import DownloadKit
import Foundation
import ThermoL10n
import VideoKit

/// The download kits word their failures in Chinese. Chinese users read those as they are; everyone
/// else gets the kind of failure in their language, with the service's own message kept as detail.
enum YunXErrorText {
    static func text(_ error: any Error, language: Language = L10n.current) -> String {
        if let text = transferFailure(error) { return text }
        let original = (error as? VideoParseException)?.userMessage ?? error.localizedDescription
        guard language != .simplifiedChinese else { return original }
        switch error {
        case let failure as VideoParseException:
            switch failure.kind {
            case .blocked: return tr("The site blocked this request. Try again later.")
            case .notFound: return tr("This content does not exist, was deleted, or is private.")
            case .network: return tr("The network request failed. Check your connection and try again.")
            case .unsupported: return detailed(tr("This link is not supported."), failure.message)
            case .unknown: return detailed(tr("Could not read this link. Try again later."), failure.message)
            }
        case let failure as DriveError:
            switch failure {
            case let .api(message, _): return detailed(tr("The cloud drive returned an error."), message)
            case .invalidShareLink: return tr("That link is not recognised.")
            case .loginRequired: return tr("Sign in first, then try again.")
            case .unsupported, .providerUnavailable: return tr("This cloud drive does not support that.")
            case let .timedOut(message): return detailed(tr("The cloud drive took too long to answer."), message)
            case let .insufficientSpace(required, available):
                return tr("Not enough space: %1$@ needed, %2$@ available.", SpaceGuard.formatBytes(required), SpaceGuard.formatBytes(available))
            case let .transport(code): return tr("The network request failed (%1$@).", String(code))
            }
        default: return original
        }
    }

    /// The transfer engine words its failures for logs, in English, so every language gets its own text.
    private static func transferFailure(_ error: any Error) -> String? {
        if DownloadError.isDiskFull(error) { return tr("The disk is full, so it could not be saved.") }
        let unexpected = tr("The server sent an unexpected answer. Try again later.")
        let refused = tr("This link cannot be downloaded.")
        switch error {
        case let failure as DownloadError:
            switch failure {
            case .linkExpired, .linkRequired, .htmlResponse: return tr("The download link has expired. Open the original link and download it again.")
            case let .httpStatus(code): return tr("The server refused the download (HTTP %1$@).", String(code))
            case let .retriesExhausted(_, last): return detailed(tr("The connection kept failing. Check the network, then try again."), last)
            case .remoteChanged: return tr("The file changed on the server during the download. Download it again.")
            case .corruptPart, .sizeMismatch, .incompleteData: return tr("The downloaded data was incomplete or damaged. Try again.")
            case .rangeNotHonored, .contentRangeMismatch: return unexpected
            case .unsupportedURL, .invalidHeader: return refused
            case .stateNotFound, .stateCorrupt: return tr("The saved progress could not be read. Download it again.")
            case let .io(why): return detailed(tr("The file could not be saved."), why)
            case .diskFull: return tr("The disk is full, so it could not be saved.")
            case .cancelled: return tr("Cancelled")
            }
        case let failure as HlsError:
            switch failure {
            case let .httpStatus(code): return tr("The server refused the download (HTTP %1$@).", String(code))
            case .insecureURL: return refused
            case .unsupportedPlaylist: return tr("This stream is encrypted or in a format Thermo cannot download.")
            case .limitExceeded: return tr("This stream is too large to download.")
            case .tooManyRedirects, .emptyPlaylist, .emptySegment: return unexpected
            }
        default: return nil
        }
    }

    private static func detailed(_ summary: String, _ detail: String) -> String {
        let detail = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        return detail.isEmpty ? summary : summary + "\n" + detail
    }
}
