import Foundation
import ThermoL10n

/// Search problems in the interface language. The index reports them in English, with the path at the end.
enum SearchIssueText {
    private static let withPath: [(prefix: String, format: String)] = [
        ("Could not read applications in ", "Could not read applications in %1$@"),
        ("Could not read application metadata: ", "Could not read application metadata: %1$@"),
        ("Search folder is unavailable: ", "Search folder is unavailable: %1$@"),
        ("Could not inspect ", "Could not read %1$@"),
        ("Could not read ", "Could not read %1$@")
    ]

    static func text(_ message: String) -> String {
        for (prefix, format) in withPath where message.hasPrefix(prefix + "/") {
            return tr(format, (String(message.dropFirst(prefix.count)) as NSString).abbreviatingWithTildeInPath)
        }
        return tr(message)
    }
}
