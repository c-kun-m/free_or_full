import Foundation

enum ActivityCommands {
    private static let periods: [(String, BookPeriod, Int)] = [
        ("今天",.day,0), ("今日",.day,0), ("昨天",.day,-1), ("昨日",.day,-1), ("前天",.day,-2),
        ("本周",.week,0), ("这周",.week,0), ("上周",.week,-1), ("这个星期",.week,0), ("上个星期",.week,-1),
        ("本月",.month,0), ("这个月",.month,0), ("上月",.month,-1), ("上个月",.month,-1)
    ]
    private static let ordinary = ["跑步","运动","散步","步行","走路","骑车","骑行","健身","瑜伽","喝水","喝咖啡","咖啡",
                                   "喝茶","阅读","读书","看书","学习","写作","练琴","冥想","睡觉","睡眠","游泳","跳绳","背单词","深蹲"]
    private static let help = "请把事项和数量分开说，例如「打卡瑜伽」「记录跑步 3.5 公里」或「记录阅读 30 分钟」。"
    private static let value = try! NSRegularExpression(pattern:
        #"^(.{1,48}?)(?:了)?\s*([零〇一二两三四五六七八九十百千点半0-9.]+)\s*(分钟|小时|公里|千米|步|页|毫升|杯|组|个|次)$"#)
    private static func cut(_ prefixes: [String], _ text: inout String) -> Bool {
        for prefix in prefixes where text.hasPrefix(prefix) {
            text = text.dropFirst(prefix.count).trimmingCharacters(in: CharacterSet(charactersIn: " ：:，,"))
            return true
        }
        return false
    }
    private static func period(_ text: inout String) -> (BookPeriod, Int)? {
        for (key, range, offset) in periods where cut([key], &text) { return (range, offset) }
        return nil
    }

    static func parse(_ original: String, now: Date, calendar: Calendar) -> LocalCommand? {
        var text = original.trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: "。！？!?")))
            .folding(options: .widthInsensitive, locale: Locale(identifier: "zh_CN"))
        guard !text.isEmpty, text.count <= 256 else { return nil }
        let query = cut(["帮我统计","统计一下","统计","看看","查看","查询","查一下"], &text)
        var when = period(&text)
        let direct = cut(["记录事项","事项打卡","打个卡","打卡","记事项"], &text)
        let record = !direct && cut(["帮我记录","记录一下","记录"], &text)
        if when == nil { when = period(&text) }
        let (range, offset) = when ?? (.day, 0)
        if ["事项统计","打卡记录","事项记录","打卡统计","的打卡记录","的事项统计"].contains(text) ||
            query && direct && text.isEmpty {
            return .activityReport(.init(period: range, offset: offset))
        }
        if !record && (!direct || query) {
            let questions: [(String, ActivityUnit?)] = [
                ("多少公里",.kilometers),("多长时间",.minutes),("多少分钟",.minutes),("多久",.minutes),
                ("多少毫升",.milliliters),("多少杯",.cups),("几杯",.cups),("多少页",.pages),("几页",.pages),
                ("多少步",.steps),("多少次",nil),("几次",nil),("多少组",.sets),("多少个",.items)
            ]
            for (suffix, unit) in questions where text.hasSuffix(suffix) {
                var name = DayActivity.clean(String(text.dropLast(suffix.count)))
                if name.hasSuffix("了") { name = DayActivity.clean(String(name.dropLast())) }
                guard !name.isEmpty, query || ordinary.contains(name) else { continue }
                return .activityReport(.init(period: range, offset: offset, title: name, unit: unit, countOnly: unit == nil))
            }
            if query && !text.isEmpty && (direct || ordinary.contains(text)) {
                return .activityReport(.init(period: range, offset: offset, title: DayActivity.clean(text)))
            }
        }
        guard !query else { return nil }
        let date = calendar.date(byAdding: .day, value: offset, to: now) ?? now
        if let match = value.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) {
            let input = text as NSString
            let name = DayActivity.clean(input.substring(with: match.range(at: 1)))
            guard direct || record || ordinary.contains(name) else { return nil }
            let unitText = input.substring(with: match.range(at: 3))
            guard range == .day, name.rangeOfCharacter(from: .decimalDigits) == nil,
                  !name.contains(where: { "-+.,，。元块".contains($0) }),
                  let quantity = ActivityUnit.quantity(input.substring(with: match.range(at: 2))),
                  let unit = ActivityUnit(rawValue: unitText == "小时" ? "分钟" : unitText == "千米" ? "公里" : unitText)
            else { return .clarify(help) }
            let item = DayActivity(date: date, title: name, unit: unit, amount: quantity * (unitText == "小时" ? 60 : 1))
            return item.valid ? .activity(item) : .clarify(help)
        }
        if direct {
            let name = DayActivity.clean(text)
            let item = DayActivity(date: date, title: name)
            guard range == .day, item.valid, name.count <= 24,
                  !name.contains(where: { $0.isNumber || "，。,？?元块".contains($0) }),
                  !name.hasSuffix("分钟"), !name.hasSuffix("公里") else { return .clarify(help) }
            return .activity(item)
        }
        return nil
    }
}
