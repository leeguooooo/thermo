import Foundation

/// Dates and clocks typed into search: "today + 45 days", "3周前", "距离2027-02-17还有几天", "time in tokyo",
/// "伦敦下午3点". The time zones are the ones macOS ships. Like `SearchAnswer`, anything that does not read
/// entirely as one of those gives nil.
enum SearchDates {
    struct Context {
        var now: Date
        var zone: TimeZone
        var locale: Locale
        var calendar: Calendar {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone; calendar.locale = locale
            return calendar
        }
    }

    /// `text` is lower-cased, with single spaces and no closing question mark.
    static func answer(_ text: String, _ context: Context) -> SearchAnswer? {
        shifted(text, context) ?? between(text, context) ?? clock(text, context)
    }

    // MARK: A day some time away

    private static let units: [String: (Calendar.Component, Int)] = {
        var all: [String: (Calendar.Component, Int)] = [:]
        for (component, count, names) in [(Calendar.Component.day, 1, "day days 天 日"), (.day, 7, "week weeks 周 星期 个星期 礼拜 个礼拜"),
                                          (.month, 1, "month months 个月"), (.year, 1, "year years 年")] {
            for name in names.split(separator: " ") { all[String(name)] = (component, count) }
        }
        return all
    }()
    private static let unit = "(" + units.keys.sorted { $0.count > $1.count }.joined(separator: "|") + ")"

    private static func shifted(_ text: String, _ context: Context) -> SearchAnswer? {
        let start: Date, sign: Int, amount: String, name: String
        if let part = match(text, #"^(.+?) ?([+-]) ?([0-9]{1,5}) ?\#(unit)$"#), let from = day(part[1], context) {
            (start, sign, amount, name) = (from, part[2] == "-" ? -1 : 1, part[3], part[4])
        } else if let part = match(text, #"^(?:in )([0-9]{1,5}) ?\#(unit)$"#) ?? match(text, #"^([0-9]{1,5}) ?\#(unit) ?(?:from now|from today|后|以后|之后)$"#) {
            (start, sign, amount, name) = (context.now, 1, part[1], part[2])
        } else if let part = match(text, #"^([0-9]{1,5}) ?\#(unit) ?(?:ago|前|以前|之前)$"#) {
            (start, sign, amount, name) = (context.now, -1, part[1], part[2])
        } else { return nil }
        let calendar = context.calendar
        guard let count = Int(amount), let (component, size) = units[name],
              let end = calendar.date(byAdding: component, value: sign * count * size, to: calendar.startOfDay(for: start)),
              (1...9999).contains(calendar.component(.year, from: end)), calendar.component(.era, from: end) == 1 else { return nil }
        return .init(question: text, display: shown(end, "yMMMdEEE", context), copy: plain(end, context))
    }

    // MARK: Days between two dates

    private static func between(_ text: String, _ context: Context) -> SearchAnswer? {
        let calendar = context.calendar
        let first: Date, last: Date
        if let part = match(text, #"^(?:how many )?days (?:until|till|to) (.+)$"#) ?? match(text, #"^(?:距离?|离|到) ?(.+?) ?(?:还有|有|还剩|剩)? ?(?:多少|几) ?天$"#),
           let to = day(part[1], context, upcoming: true) {
            (first, last) = (context.now, to)
        } else if let part = match(text, #"^(?:how many )?days since (.+)$"#) ?? match(text, #"^(.+?) ?(?:到现在|到今天|至今) ?(?:有|过了)? ?(?:多少|几) ?天$"#), let from = day(part[1], context) {
            (first, last) = (from, context.now)
        } else if let part = match(text, #"^(?:days (?:between|from) )?(.+?) ?(?: to | and |到|至|->) ?(.+?) ?(?:有?(?:多少|几) ?天)?$"#),
                  let from = day(part[1], context), let to = day(part[2], context) {
            (first, last) = (from, to)
        } else if let part = match(text, #"^(.+) - (.+)$"#), let to = day(part[1], context), let from = day(part[2], context) {
            (first, last) = (from, to)
        } else { return nil }
        let from = calendar.startOfDay(for: first), to = calendar.startOfDay(for: last)
        // Counted without a time zone: where clocks change at midnight, a day can begin at 01:00.
        var counting = Calendar(identifier: .gregorian); counting.timeZone = .gmt
        func bare(_ date: Date) -> Date? { counting.date(from: calendar.dateComponents([.year, .month, .day], from: date)) }
        guard let start = bare(from), let end = bare(to), let days = counting.dateComponents([.day], from: start, to: end).day else { return nil }
        let names = DateComponentsFormatter()
        names.allowedUnits = [.day]; names.unitsStyle = .full; names.calendar = calendar
        return .init(question: plain(from, context) + " → " + plain(to, context), display: names.string(from: DateComponents(day: days)) ?? String(days), copy: String(days))
    }

    /// A day as people write it. A day and month alone is this year's, or the next one when counting towards it.
    private static func day(_ text: String, _ context: Context, upcoming: Bool = false) -> Date? {
        let calendar = context.calendar, today = calendar.startOfDay(for: context.now)
        let near = ["today": 0, "now": 0, "今天": 0, "现在": 0, "tomorrow": 1, "明天": 1, "yesterday": -1, "昨天": -1, "后天": 2, "前天": -2]
        if let offset = near[text] { return calendar.date(byAdding: .day, value: offset, to: today) }
        func date(_ year: Int, _ month: String, _ day: String) -> Date? {
            let parts = DateComponents(calendar: calendar, timeZone: context.zone, year: year, month: Int(month), day: Int(day))
            return parts.isValidDate ? calendar.date(from: parts) : nil
        }
        if let part = match(text, #"^([0-9]{4})([-/.])([0-9]{1,2})([-/.])([0-9]{1,2})$"#), part[2] == part[4] { return date(Int(part[1]) ?? 0, part[3], part[5]) }
        if let part = match(text, "^([0-9]{4}) ?年 ?([0-9]{1,2}) ?月 ?([0-9]{1,2}) ?[日号]?$") { return date(Int(part[1]) ?? 0, part[2], part[3]) }
        if let part = match(text, "^([0-9]{1,2}) ?月 ?([0-9]{1,2}) ?[日号]?$") {
            let year = calendar.component(.year, from: today)
            // 29 February may be years away.
            for next in year...(upcoming ? year + 8 : year) { if let found = date(next, part[1], part[2]), !upcoming || found >= today { return found } }
        }
        return nil
    }

    // MARK: Clocks elsewhere

    private static let places: [String: String] = {
        var all: [String: String] = [:]
        for (zone, names) in [
            ("Asia/Shanghai", "beijing,shanghai,shenzhen,guangzhou,china,北京,上海,深圳,广州,中国"), ("Asia/Hong_Kong", "hong kong,hongkong,香港"), ("Asia/Macau", "macau,澳门"),
            ("Asia/Taipei", "taipei,taiwan,台北,台湾"), ("Asia/Tokyo", "tokyo,osaka,japan,jst,东京,大阪,日本"), ("Asia/Seoul", "seoul,korea,kst,首尔,韩国"),
            ("Asia/Singapore", "singapore,新加坡"), ("Asia/Kuala_Lumpur", "kuala lumpur,吉隆坡,马来西亚"), ("Asia/Bangkok", "bangkok,thailand,曼谷,泰国"),
            ("Asia/Jakarta", "jakarta,雅加达"), ("Asia/Manila", "manila,philippines,马尼拉,菲律宾"), ("Asia/Ho_Chi_Minh", "ho chi minh city,hanoi,vietnam,胡志明市,河内,越南"),
            ("Asia/Kolkata", "delhi,new delhi,mumbai,bangalore,india,新德里,德里,孟买,班加罗尔,印度"), ("Asia/Dubai", "dubai,abu dhabi,迪拜,阿布扎比"), ("Asia/Riyadh", "riyadh,利雅得"),
            ("Asia/Jerusalem", "tel aviv,jerusalem,israel,特拉维夫,耶路撒冷,以色列"), ("Europe/Istanbul", "istanbul,turkey,伊斯坦布尔,土耳其"), ("Europe/Moscow", "moscow,莫斯科"),
            ("Europe/London", "london,uk,bst,伦敦,英国"), ("Europe/Dublin", "dublin,ireland,都柏林,爱尔兰"), ("Europe/Lisbon", "lisbon,portugal,里斯本,葡萄牙"),
            ("Europe/Paris", "paris,france,巴黎,法国"), ("Europe/Berlin", "berlin,munich,frankfurt,germany,cet,柏林,慕尼黑,法兰克福,德国"), ("Europe/Amsterdam", "amsterdam,netherlands,阿姆斯特丹,荷兰"),
            ("Europe/Brussels", "brussels,布鲁塞尔"), ("Europe/Madrid", "madrid,barcelona,spain,马德里,巴塞罗那,西班牙"), ("Europe/Rome", "rome,milan,italy,罗马,米兰,意大利"),
            ("Europe/Zurich", "zurich,geneva,switzerland,苏黎世,日内瓦,瑞士"), ("Europe/Vienna", "vienna,维也纳"), ("Europe/Prague", "prague,布拉格"), ("Europe/Warsaw", "warsaw,poland,华沙,波兰"),
            ("Europe/Stockholm", "stockholm,sweden,斯德哥尔摩,瑞典"), ("Europe/Oslo", "oslo,norway,奥斯陆,挪威"), ("Europe/Copenhagen", "copenhagen,denmark,哥本哈根,丹麦"),
            ("Europe/Helsinki", "helsinki,finland,赫尔辛基,芬兰"), ("Europe/Athens", "athens,greece,雅典,希腊"), ("Africa/Cairo", "cairo,egypt,开罗,埃及"),
            ("Africa/Johannesburg", "johannesburg,cape town,约翰内斯堡,开普敦,南非"), ("Africa/Nairobi", "nairobi,内罗毕"), ("Africa/Lagos", "lagos,拉各斯"),
            ("America/New_York", "new york,nyc,boston,washington,miami,atlanta,et,est,edt,纽约,波士顿,华盛顿,迈阿密,亚特兰大,美东"),
            ("America/Chicago", "chicago,houston,dallas,austin,芝加哥,休斯敦,达拉斯,奥斯汀"), ("America/Denver", "denver,丹佛"), ("America/Phoenix", "phoenix,凤凰城"),
            ("America/Los_Angeles", "los angeles,san francisco,sf,seattle,san diego,las vegas,silicon valley,pt,pst,pdt,洛杉矶,旧金山,西雅图,圣地亚哥,拉斯维加斯,硅谷,美西"),
            ("America/Toronto", "toronto,montreal,ottawa,多伦多,蒙特利尔,渥太华"), ("America/Vancouver", "vancouver,温哥华"), ("America/Mexico_City", "mexico city,墨西哥城"),
            ("America/Sao_Paulo", "sao paulo,rio de janeiro,圣保罗,里约热内卢"), ("America/Argentina/Buenos_Aires", "buenos aires,布宜诺斯艾利斯"), ("Pacific/Honolulu", "honolulu,hawaii,火奴鲁鲁,檀香山,夏威夷"),
            ("Australia/Sydney", "sydney,canberra,悉尼,堪培拉"), ("Australia/Melbourne", "melbourne,墨尔本"), ("Australia/Brisbane", "brisbane,布里斯班"), ("Australia/Perth", "perth,珀斯"),
            ("Pacific/Auckland", "auckland,wellington,new zealand,奥克兰,惠灵顿,新西兰"), ("GMT", "utc,gmt"),
        ] { for name in names.split(separator: ",") { all[String(name)] = zone } }
        return all
    }()
    private static func place(_ name: String) -> TimeZone? { places[name.trimmingCharacters(in: .whitespaces)].flatMap(TimeZone.init(identifier:)) }

    private static func clock(_ text: String, _ context: Context) -> SearchAnswer? {
        if let part = match(text, #"^(?:what time is it in|current time in|time in|time now in) (.+)$"#) ?? match(text, #"^(.+?) time(?: now)?$"#)
            ?? match(text, #"^(.+?) ?(?:现在)?(?:的)?(?:时间|几点了?)$"#), let zone = place(part[1]) {
            return .init(question: name(zone, context), display: shown(context.now, "MMMdEEEjmm", context, zone), copy: shown(context.now, "jmm", context, zone))
        }
        let hour = "(?:(上午|早上|凌晨|中午|下午|晚上) ?)?([0-9]{1,2})(?::([0-9]{2})|点(?:([0-9]{1,2})分?|(半))?)? ?(am|pm)?"
        let into = "(?: ?(?: to | in |->|是|换成|转成|转|换) ?(.+?)(?:时间|几点| time)*)?"
        let hit: [String], from: String
        if let part = match(text, "^\(hour)(?: in | )(.+?)(?: time)?\(into)$"), place(part[7]) != nil { hit = part; from = part[7] }
        else if let part = match(text, "^(.+?)(?:时间)? ?\(hour)\(into)$"), place(part[1]) != nil { hit = [part[0]] + part[2...7] + [part[1], part[8]]; from = part[1] }
        else { return nil }
        // "london 3" says no time of day.
        guard var hours = Int(hit[2]), !hit[1].isEmpty || !hit[3].isEmpty || !hit[6].isEmpty || text.contains("点"),
              let source = place(from), let target = hit[8].isEmpty ? context.zone : place(hit[8]) else { return nil }
        let spoken = hours
        let minutes = hit[5].isEmpty ? Int(hit[3]) ?? Int(hit[4]) ?? 0 : 30
        if hit[6].isEmpty == false || ["下午", "晚上", "中午"].contains(hit[1]) {
            if !hit[6].isEmpty { guard (1...12).contains(hours) else { return nil } }
            if hit[6] == "am" { hours %= 12 }
            else if hit[6] == "pm" || hit[1] == "下午" || hit[1] == "晚上" || (hit[1] == "中午" && hours < 11) { if hours < 12 { hours += 12 } }
        }
        if hit[6].isEmpty, hit[1] == "凌晨", hours == 12 { hours = 0 }
        // Midnight at the end of the evening is the next day; "晚上1点" could be meant either way.
        let night = hit[6].isEmpty && hit[1] == "晚上"
        if night, (1...4).contains(spoken) { return nil }
        if night, spoken == 12 || spoken == 0 { hours = 24 }
        guard (0...(night ? 24 : 23)).contains(hours), (0...59).contains(minutes) else { return nil }
        // The day meant is today where that clock hangs.
        var there = context.calendar; there.timeZone = source
        var parts = there.dateComponents([.year, .month, .day], from: context.now)
        parts.hour = hours; parts.minute = minutes
        guard let moment = there.date(from: parts) else { return nil }
        return .init(question: shown(moment, "MMMdjmm", context, source) + " " + name(source, context) + " → " + name(target, context),
                     display: shown(moment, "MMMdEEEjmm", context, target), copy: shown(moment, "jmm", context, target))
    }

    // MARK: Text

    private static func name(_ zone: TimeZone, _ context: Context) -> String {
        zone.identifier == "GMT" ? "UTC" : zone.localizedName(for: .generic, locale: context.locale) ?? zone.identifier
    }
    private static func shown(_ date: Date, _ template: String, _ context: Context, _ zone: TimeZone? = nil) -> String {
        let format = DateFormatter()
        format.calendar = context.calendar; format.locale = context.locale; format.timeZone = zone ?? context.zone
        format.setLocalizedDateFormatFromTemplate(template)
        // Newer systems put a narrow space before AM and PM, which pastes badly.
        return format.string(from: date).replacingOccurrences(of: "\u{202F}", with: " ")
    }
    private static func plain(_ date: Date, _ context: Context) -> String {
        let parts = context.calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
    /// The whole match and its groups; a group that took no part is empty.
    private static func match(_ text: String, _ pattern: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern), let found = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (0..<found.numberOfRanges).map { Range(found.range(at: $0), in: text).map { String(text[$0]) } ?? "" }
    }
}
