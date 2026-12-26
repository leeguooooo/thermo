import CoreGraphics
import Foundation

/// Finds text in a recognized screenshot that people usually hide before sharing it. On-device and
/// pattern based, so it can miss things: the person still checks the picture.
public enum CaptureSensitiveText {
    public enum Kind: String, CaseIterable, Sendable { case email, phone, idNumber, card, address, secret }
    public struct Match: Equatable, Sendable { public let kind: Kind; public let range: NSRange }

    private struct Rule { let kind: Kind; let regex: NSRegularExpression; let group: Int; let accepts: (@Sendable (String) -> Bool)? }
    private static let rules: [Rule] = {
        func rule(_ kind: Kind, _ pattern: String, group: Int = 0, accepts: (@Sendable (String) -> Bool)? = nil) -> Rule {
            // The patterns are constants covered by tests.
            Rule(kind: kind, regex: try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive]), group: group, accepts: accepts)
        }
        return [
            rule(.email, #"[a-z0-9._%+\-]+ ?@ ?[a-z0-9\-]+(?:\.[a-z0-9\-]+)*\.[a-z]{2,}"#),
            rule(.idNumber, #"(?<![0-9])[1-9][0-9]{5}(?:19|20)[0-9]{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12][0-9]|3[01])[0-9]{3}[0-9x](?![0-9a-z])"#),
            rule(.phone, #"(?<![0-9.])(?:\+?86[ \-]?)?1[3-9][0-9][ \-]?[0-9]{4}[ \-]?[0-9]{4}(?![0-9])"#),
            rule(.phone, #"(?<![0-9a-z])\+[1-9][0-9]{0,2}[ \-]?(?:\([0-9]{1,4}\)[ \-]?)?[0-9]{2,4}(?:[ \-]?[0-9]{2,4}){1,3}(?![0-9])"#),
            rule(.phone, #"(?<![0-9])\(?[2-9][0-9]{2}\)?[ \-][0-9]{3}-[0-9]{4}(?![0-9])"#),
            rule(.card, #"(?<![0-9])[0-9](?:[ \-]?[0-9]){12,18}(?![0-9])"#, accepts: { luhn($0) }),
            rule(.address, #"(?<![0-9.])(?:[0-9]{1,3}\.){3}[0-9]{1,3}(?![0-9.])"#, accepts: { text in
                let parts = text.split(separator: ".").compactMap { Int($0) }
                return parts.count == 4 && parts.allSatisfy { $0 < 256 } && text != "127.0.0.1" && text != "0.0.0.0"
            }),
            rule(.secret, #"(?<![a-z0-9])(?:sk|pk|rk)[-_][a-z0-9_\-]{16,}|(?<![a-z0-9])(?:gh[pousr]|github_pat|glpat|xox[abprs])[-_][a-z0-9_\-]{10,}|(?<![a-z0-9])(?:AKIA|ASIA)[0-9A-Z]{16}(?![a-z0-9])|(?<![a-z0-9])AIza[a-z0-9_\-]{30,}|(?<![a-z0-9])eyJ[a-z0-9_\-]{8,}\.[a-z0-9_\-]{8,}(?:\.[a-z0-9_\-]+)?"#),
            // The value after a label, not the label itself.
            rule(.secret, #"(?:password|passwd|pwd|passcode|secret|token|api[ _\-]?key|access[ _\-]?key|authorization|密码|口令|密钥|验证码)["']?[ \t]*(?:is|是|为)?[ \t]*[:=：][ \t]*["']?(?:bearer[ \t]+)?([^\s"',，。;；]{4,})"#, group: 1),
        ]
    }()

    /// Matches in reading order; ones that overlap are merged into the first kind that claimed them.
    public static func matches(in text: String) -> [Match] {
        let source = text as NSString, whole = NSRange(location: 0, length: source.length)
        var found: [Match] = []
        for rule in rules {
            rule.regex.enumerateMatches(in: text, range: whole) { result, _, _ in
                guard let range = result?.range(at: rule.group), range.location != NSNotFound, range.length > 0 else { return }
                if let accepts = rule.accepts, !accepts(source.substring(with: range)) { return }
                if let index = found.firstIndex(where: { NSIntersectionRange($0.range, range).length > 0 }) {
                    found[index] = Match(kind: found[index].kind, range: NSUnionRange(found[index].range, range))
                } else { found.append(Match(kind: rule.kind, range: range)) }
            }
        }
        return found.sorted { $0.range.location < $1.range.location }
    }

    /// The areas to cover, in image pixels with the origin at the bottom left like annotations.
    /// `unplaced` counts matches whose position Vision did not give.
    public static func areas(in recognition: CaptureRecognition, size: CGSize) -> (rects: [CGRect], unplaced: Int) {
        var rects: [CGRect] = [], unplaced = 0
        let image = CGRect(origin: .zero, size: size)
        for match in matches(in: recognition.text) {
            let boxes = recognition.segments.filter { NSIntersectionRange($0.range, match.range).length > 0 }.map(\.bounds)
            guard let first = boxes.first else { unplaced += 1; continue }
            let box = boxes.dropFirst().reduce(first) { $0.union($1) }
            let rect = CGRect(x: box.minX * size.width, y: box.minY * size.height, width: box.width * size.width, height: box.height * size.height)
            // Character boxes are tight; a margin keeps the edges of letters from showing.
            let margin = max(2, rect.height * 0.15)
            let covered = rect.insetBy(dx: -margin, dy: -margin).integral.intersection(image)
            if covered.isEmpty { unplaced += 1 } else { rects.append(covered) }
        }
        return (rects, unplaced)
    }

    /// The check digit every payment card number carries; order numbers rarely pass.
    static func luhn(_ text: String) -> Bool {
        let digits = text.compactMap(\.wholeNumberValue)
        guard (13...19).contains(digits.count), Set(digits).count > 1 else { return false }
        let sum = digits.reversed().enumerated().reduce(0) { total, item in
            let (index, digit) = item
            guard index % 2 == 1 else { return total + digit }
            return total + (digit > 4 ? digit * 2 - 9 : digit * 2)
        }
        return sum % 10 == 0
    }
}
