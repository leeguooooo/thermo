import CloudDriveKit
import Foundation
import ThermoL10n
import VideoKit

/// The download kits word their failures in Chinese. Chinese users read those as they are; everyone
/// else gets the kind of failure in their language, with the service's own message kept as detail.
enum YunXErrorText {
    static func text(_ error: any Error, language: Language = L10n.current) -> String {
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

    private static func detailed(_ summary: String, _ detail: String) -> String {
        let detail = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        return detail.isEmpty ? summary : summary + "\n" + detail
    }
}
