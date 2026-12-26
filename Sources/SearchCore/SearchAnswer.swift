import Foundation

/// The answer to something typed as a sum ("15% of 240", "(3+4)*2") or a conversion ("72 f to c",
/// "5 斤换kg", "0xff"), or a date or a clock elsewhere (`SearchDates`). Everything is computed here; nothing leaves the Mac. Anything that does not
/// read entirely as one of those gives nil, so names, dates and versions stay ordinary searches.
public struct SearchAnswer: Sendable, Equatable {
    /// What was understood, for example "72 °F".
    public let question: String
    /// Grouped for reading: "1,234.5 km".
    public let display: String
    /// The bare number, for pasting into a sheet or code.
    public let copy: String

    public static func answer(_ raw: String, now: Date = Date(), zone: TimeZone = .current, locale: Locale = .current) -> SearchAnswer? {
        let text = normalized(raw)
        guard !text.isEmpty, text.utf8.count <= 200 else { return nil }
        if let dated = SearchDates.answer(text, .init(now: now, zone: zone, locale: locale)) { return dated }
        guard text.contains(where: \.isNumber) || text.contains("pi") else { return nil }
        return conversion(text) ?? radix(text) ?? sum(text)
    }

    // MARK: Sums

    private static func sum(_ text: String) -> SearchAnswer? {
        // A date, a phone number or a version is a name to look for, not a subtraction.
        if text.range(of: #"^[0-9]+([-/.][0-9]+){2,}$"#, options: .regularExpression) != nil { return nil }
        if text.range(of: #"^0[0-9]*-[0-9]+$"#, options: .regularExpression) != nil { return nil }
        var parser = Parser(text)
        guard let value = parser.parse(), parser.operations > 0, value.isFinite, let shown = format(value) else { return nil }
        return .init(question: text, display: shown.display, copy: shown.copy)
    }

    private struct Parser {
        private let s: [Character]
        private var i = 0
        private var depth = 0
        private(set) var operations = 0
        init(_ text: String) { s = Array(text) }

        /// A percentage keeps its own mark so "200 + 10%" adds ten percent of 200, as calculators do.
        private struct Term { var value: Double; var percent = false }

        mutating func parse() -> Double? {
            guard let value = addition() else { return nil }
            space()
            return i == s.count ? value.value : nil
        }
        private mutating func space() { while i < s.count, s[i] == " " { i += 1 } }
        private mutating func take(_ c: Character) -> Bool {
            space()
            guard i < s.count, s[i] == c else { return false }
            i += 1; return true
        }
        private mutating func word(_ w: String) -> Bool {
            space()
            let end = i + w.count
            guard end <= s.count, String(s[i..<end]) == w, end == s.count || !s[end].isLetter else { return false }
            i = end; return true
        }
        private mutating func addition() -> Term? {
            guard var left = product() else { return nil }
            while true {
                let sign: Double
                if take("+") { sign = 1 } else if take("-") { sign = -1 } else { return left }
                guard let right = product() else { return nil }
                operations += 1
                left = Term(value: left.value + sign * (right.percent && !left.percent ? left.value * right.value : right.value),
                            percent: left.percent && right.percent)
            }
        }
        private mutating func product() -> Term? {
            guard var left = power() else { return nil }
            while true {
                if take("*") || word("x") || word("of") {
                    guard let right = power() else { return nil }
                    left = Term(value: left.value * right.value)
                } else if take("/") {
                    guard let right = power(), right.value != 0 else { return nil }
                    left = Term(value: left.value / right.value)
                } else if word("mod") {
                    guard let right = power(), right.value != 0 else { return nil }
                    left = Term(value: left.value.truncatingRemainder(dividingBy: right.value))
                } else { return left }
                operations += 1
            }
        }
        private mutating func power() -> Term? {
            depth += 1; defer { depth -= 1 }
            guard depth < 40 else { return nil }
            // -2^2 is -4: the sign applies after the power.
            if take("-") { return power().map { Term(value: -$0.value, percent: $0.percent) } }
            if take("+") { return power() }
            guard let base = postfix() else { return nil }
            guard take("^") else { return base }
            guard let exponent = power() else { return nil }
            operations += 1
            return Term(value: pow(base.value, exponent.value))
        }
        private mutating func postfix() -> Term? {
            guard var value = atom() else { return nil }
            while take("%") { value = Term(value: value.value / 100, percent: true); operations += 1 }
            return value
        }
        private static let functions: [(String, @Sendable (Double) -> Double)] = [
            ("sqrt", { $0.squareRoot() }), ("abs", { abs($0) }), ("round", { $0.rounded() }), ("floor", { $0.rounded(.down) }),
            ("ceil", { $0.rounded(.up) }), ("ln", { log($0) }), ("log", { log10($0) }),
            ("sin", { sin($0) }), ("cos", { cos($0) }), ("tan", { tan($0) }),
        ]
        private mutating func atom() -> Term? {
            depth += 1; defer { depth -= 1 }
            guard depth < 40 else { return nil }
            if take("(") {
                guard let inside = addition(), take(")") else { return nil }
                return Term(value: inside.value)
            }
            if word("pi") { operations += 1; return Term(value: .pi) }
            for (name, body) in Self.functions {
                space()
                let end = i + name.count
                guard end < s.count, String(s[i..<end]) == name else { continue }
                let start = i
                i = end
                guard take("("), let inside = addition(), take(")") else { i = start; return nil }
                operations += 1
                return Term(value: body(inside.value))
            }
            space()
            let start = i
            while i < s.count, s[i].isASCII, s[i].isNumber || s[i] == "." || s[i] == "," { i += 1 }
            guard i > start else { return nil }
            return SearchAnswer.number(String(s[start..<i])).map { Term(value: $0) }
        }
    }

    // MARK: Conversions

    private enum Kind { case length, mass, area, volume, speed, time, data, temperature, energy, pressure, angle }
    private struct Unit { let kind: Kind; let factor: Double; let symbol: String }

    private static let units: [String: Unit] = {
        var all: [String: Unit] = [:]
        func add(_ kind: Kind, _ factor: Double, _ symbol: String, _ names: String) {
            for name in names.split(separator: " ") { all[String(name)] = Unit(kind: kind, factor: factor, symbol: symbol) }
        }
        add(.length, 1e-3, "mm", "mm millimeter millimeters 毫米"); add(.length, 1e-2, "cm", "cm centimeter centimeters 厘米 公分")
        add(.length, 1, "m", "m meter meters metre metres 米"); add(.length, 1e3, "km", "km kilometer kilometers 公里 千米")
        add(.length, 0.0254, "in", "in inch inches 英寸 寸"); add(.length, 0.3048, "ft", "ft foot feet 英尺")
        add(.length, 0.9144, "yd", "yd yard yards 码"); add(.length, 1609.344, "mi", "mi mile miles 英里")
        add(.length, 1852, "nmi", "nmi 海里"); add(.length, 500, "里", "里 华里")
        add(.mass, 1e-6, "mg", "mg 毫克"); add(.mass, 1e-3, "g", "g gram grams 克"); add(.mass, 1, "kg", "kg kilo kilos kilogram kilograms 千克 公斤")
        add(.mass, 1000, "t", "t ton tons tonne tonnes 吨"); add(.mass, 0.5, "斤", "斤 市斤"); add(.mass, 0.05, "两", "两")
        add(.mass, 0.45359237, "lb", "lb lbs pound pounds 磅"); add(.mass, 0.028349523125, "oz", "oz ounce ounces 盎司")
        add(.area, 1, "m²", "m2 m² sqm 平方米 平米 平"); add(.area, 1e6, "km²", "km2 km² 平方公里"); add(.area, 1e4, "ha", "ha hectare hectares 公顷")
        add(.area, 0.09290304, "ft²", "ft2 ft² sqft 平方英尺"); add(.area, 4046.8564224, "acre", "acre acres 英亩"); add(.area, 10000.0 / 15, "亩", "亩")
        add(.volume, 1e-3, "mL", "ml 毫升"); add(.volume, 1, "L", "l liter liters litre litres 升"); add(.volume, 1000, "m³", "m3 m³ 立方米")
        add(.volume, 3.785411784, "gal", "gal gallon gallons 加仑"); add(.volume, 0.2365882365, "cup", "cup cups 杯")
        add(.volume, 0.0295735295625, "fl oz", "floz")
        add(.speed, 1, "m/s", "m/s mps"); add(.speed, 1 / 3.6, "km/h", "km/h kmh kph 公里/小时"); add(.speed, 0.44704, "mph", "mph"); add(.speed, 1852.0 / 3600, "kn", "kn knot knots 节")
        add(.time, 1e-3, "ms", "ms 毫秒"); add(.time, 1, "s", "s sec secs second seconds 秒"); add(.time, 60, "min", "min mins minute minutes 分钟")
        add(.time, 3600, "h", "h hr hrs hour hours 小时"); add(.time, 86400, "d", "d day days 天"); add(.time, 604800, "wk", "week weeks 周 星期")
        // Decimal and binary sizes are both common on a Mac, so each keeps its own name. A lower-case b is read as bytes.
        for (power, letter) in ["k", "m", "g", "t", "p"].enumerated() {
            let shown = letter == "k" ? "k" : letter.uppercased()
            add(.data, pow(1000, Double(power + 1)), shown + "B", letter + "b")
            add(.data, pow(1024, Double(power + 1)), letter.uppercased() + "iB", letter + "ib")
            add(.data, pow(1000, Double(power + 1)) / 8, shown + "bit", letter + "bit " + letter + "bps")
        }
        add(.data, 1, "B", "b byte bytes 字节"); add(.data, 0.125, "bit", "bit bits 比特")
        add(.temperature, 1, "°C", "c °c ℃ celsius 摄氏度 摄氏"); add(.temperature, 2, "°F", "f °f ℉ fahrenheit 华氏度 华氏"); add(.temperature, 3, "K", "k kelvin 开尔文")
        add(.energy, 1, "J", "j joule joules 焦耳 焦"); add(.energy, 1000, "kJ", "kj 千焦"); add(.energy, 4184, "kcal", "kcal 大卡 千卡"); add(.energy, 4.184, "cal", "cal 卡")
        add(.energy, 3600, "Wh", "wh"); add(.energy, 3.6e6, "kWh", "kwh 度 度电")
        add(.pressure, 1, "Pa", "pa"); add(.pressure, 1000, "kPa", "kpa"); add(.pressure, 1e5, "bar", "bar"); add(.pressure, 6894.757293168, "psi", "psi"); add(.pressure, 101325, "atm", "atm")
        add(.angle, .pi / 180, "°", "deg degree degrees"); add(.angle, 1, "rad", "rad radian radians")
        return all
    }()

    private static func conversion(_ text: String) -> SearchAnswer? {
        // "10 km in mi", "10km to mi", "5斤换kg", "100 gb = gib"
        let pattern = #"^(-?[0-9][0-9.,]*) ?([^0-9 ]+[0-9]?) ?(?: to | in | as |=|->|换成|换算成|换算|转换成|转成|转|换|等于多少|是多少) ?([^0-9 ]+[0-9]?)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        func part(_ index: Int) -> String { Range(match.range(at: index), in: text).map { String(text[$0]) } ?? "" }
        guard let value = number(part(1)), let from = units[part(2)], let to = units[part(3)], from.kind == to.kind else { return nil }
        let result: Double
        if from.kind == .temperature {
            let celsius = from.factor == 1 ? value : from.factor == 2 ? (value - 32) / 1.8 : value - 273.15
            guard celsius >= -273.15 - 1e-9 else { return nil }
            result = to.factor == 1 ? celsius : to.factor == 2 ? celsius * 1.8 + 32 : celsius + 273.15
        } else { result = value * from.factor / to.factor }
        // Seven digits: a converted measurement is not more exact than that.
        guard result.isFinite, let shown = format(result, digits: 7), let asked = format(value) else { return nil }
        return .init(question: asked.display + " " + from.symbol, display: shown.display + " " + to.symbol, copy: shown.copy)
    }

    // MARK: Number bases

    private static func radix(_ text: String) -> SearchAnswer? {
        for (prefix, base) in [("0x", 16), ("0b", 2), ("0o", 8)] where text.hasPrefix(prefix) {
            guard let value = UInt64(text.dropFirst(2), radix: base) else { return nil }
            return .init(question: text, display: grouped(String(value)), copy: String(value))
        }
        for (suffixes, base, prefix) in [([" in hex", " to hex", "转十六进制"], 16, "0x"), ([" in binary", " to binary", " in bin", " to bin", "转二进制"], 2, "0b")] {
            for suffix in suffixes where text.hasSuffix(suffix) {
                guard let value = UInt64(text.dropLast(suffix.count).trimmingCharacters(in: .whitespaces)) else { return nil }
                let digits = prefix + String(value, radix: base)
                return .init(question: String(value), display: digits, copy: digits)
            }
        }
        return nil
    }

    // MARK: Text

    private static func normalized(_ raw: String) -> String {
        var text = raw.precomposedStringWithCompatibilityMapping.lowercased()
        // Compatibility mapping turns ² and ³ into digits, ℃ into °c and full-width signs into ASCII ones.
        for (a, b) in [("×", "*"), ("÷", "/"), ("−", "-"), ("–", "-"), ("**", "^"), ("π", "pi"), ("√", "sqrt"), ("、", ",")] {
            text = text.replacingOccurrences(of: a, with: b)
        }
        text = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        while let last = text.last, last == "=" || last == "?" { text.removeLast(); while text.last == " " { text.removeLast() } }
        return text
    }
    /// Commas only as thousands separators: "1,234.5" is a number, "1,2" is not.
    fileprivate static func number(_ text: String) -> Double? {
        if text.contains(",") {
            guard text.range(of: #"^-?[0-9]{1,3}(,[0-9]{3})+(\.[0-9]*)?$"#, options: .regularExpression) != nil else { return nil }
        }
        return Double(text.replacingOccurrences(of: ",", with: ""))
    }
    private static func format(_ value: Double, digits: Int = 12) -> (display: String, copy: String)? {
        guard value.isFinite else { return nil }
        if value == 0 || abs(value) < 1e-15 { return ("0", "0") }
        let locale = Locale(identifier: "en_US_POSIX")
        if abs(value) >= 1e15 || abs(value) < 1e-6 {
            let text = String(format: "%.\(min(digits, 10))g", locale: locale, value)
            return (text, text)
        }
        // Significant digits hide binary leftovers such as 0.1 + 0.2 = 0.30000000000000004. Whole digits are never rounded away.
        let whole = abs(value) < 1 ? 0 : Int(log10(abs(value))) + 1
        let leading = abs(value) < 1 ? Int(-log10(abs(value))) : 0
        var text = String(format: "%.\(max(0, min(15, digits - whole + leading)))f", locale: locale, value)
        if text.contains(".") {
            while text.hasSuffix("0") { text.removeLast() }
            if text.hasSuffix(".") { text.removeLast() }
        }
        if text == "-0" { text = "0" }
        return (grouped(text), text)
    }
    private static func grouped(_ text: String) -> String {
        let negative = text.hasPrefix("-")
        let parts = text.drop { $0 == "-" }.split(separator: ".", maxSplits: 1)
        guard let whole = parts.first else { return text }
        var out = ""
        for (offset, digit) in whole.enumerated() {
            if offset > 0, (whole.count - offset) % 3 == 0 { out.append(",") }
            out.append(digit)
        }
        return (negative ? "-" : "") + out + (parts.count > 1 ? "." + parts[1] : "")
    }
}
