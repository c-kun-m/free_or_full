import Foundation

enum ExpenseKind: String, CaseIterable, Codable, Identifiable, Sendable {
    case food = "餐饮", transport = "交通", daily = "日用", home = "居住"
    case fun = "娱乐", health = "健康", study = "学习", other = "其他"

    var id: String { rawValue }
    var icon: String {
        switch self {
        case .food: "fork.knife"
        case .transport: "tram.fill"
        case .daily: "bag.fill"
        case .home: "house.fill"
        case .fun: "gamecontroller.fill"
        case .health: "cross.case.fill"
        case .study: "book.fill"
        case .other: "square.grid.2x2.fill"
        }
    }

    static func infer(_ title: String) -> Self {
        let keywords: [(Self, [String])] = [
            (.transport, ["打车","出租车","地铁","动车","高铁","车票","机票","单车","骑车","公交","停车","加油","滴滴","油费"]),
            (.home, ["房租","电费","水费","燃气","物业","网费","房贷"]),
            (.health, ["诊所","药店","买药","药费","医院","挂号","看病","健身","体检"]),
            (.study, ["书费","买书","课程","培训","学费","文具","教材"]),
            (.food, ["早餐","早点","早饭","中饭","午饭","午餐","晚饭","晚餐","夜宵","外卖","吃饭","餐费","面包","咖啡","奶茶","水果","买菜","饮料","蛋糕","火锅","烧烤","零食","聚餐","下午茶"]),
            (.fun, ["电影","游戏","音乐","演出","旅游","游乐","会员","门票"]),
            (.daily, ["超市","洗衣","快递","纸巾","日用","衣服","买鞋","购物","理发","话费"])
        ]
        return keywords.first { _, words in words.contains { title.contains($0) } }?.0 ?? .other
    }
}

/// What the user paid with. Nil means unknown, including records made before
/// channels existed. This is independent of how an entry arrived on this phone.
enum PaymentChannel: String, Codable, CaseIterable, Identifiable, Sendable {
    case wechat, alipay, bankCard, cash, other

    var id: Self { self }
    var label: String {
        switch self {
        case .wechat: "微信支付"
        case .alipay: "支付宝"
        case .bankCard: "银行卡直付"
        case .cash: "现金"
        case .other: "其他渠道"
        }
    }

    var icon: String {
        switch self {
        case .wechat: "message.fill"
        case .alipay: "qrcode"
        case .bankCard: "creditcard.fill"
        case .cash: "banknote.fill"
        case .other: "ellipsis.circle.fill"
        }
    }
}

struct Expense: DayEntry {
    static let tableKey = "expense"
    var id = UUID()
    var revision = 0
    var date = Date()
    var title = ""
    var fen: Int64 = 0
    var kind: ExpenseKind = .other
    var source: String?
    var offsetMinutes: Int?
    var channel: PaymentChannel?
    var channelLabel: String { channel?.label ?? "未标注" }
    var indexAmount: Int64 { fen }
    var indexGroup: String { kind.rawValue }
    var valid: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && title.count <= 100 &&
            (1...Yuan.maximum).contains(fen) && date.timeIntervalSince1970.isFinite
    }
}

struct Spending: Equatable, Sendable {
    struct Group: Identifiable, Equatable, Sendable {
        let kind: ExpenseKind
        let count: Int
        let fen: Int64
        var id: ExpenseKind { kind }
    }
    let groups: [Group]
    var fen: Int64 { groups.reduce(0) { $0 + $1.fen } }
    var count: Int { groups.reduce(0) { $0 + $1.count } }
    func summary(_ label: String) -> String {
        if count == 0 { return "\(label)还没有记录支出。" }
        let detail = groups.prefix(3).map { "\($0.kind.rawValue) \(Yuan.display($0.fen))" }.joined(separator: "，")
        return "\(label)共记录 \(count) 笔支出，合计 \(Yuan.display(fen))。\(detail)。"
    }
}

enum BookPeriod: String, CaseIterable, Identifiable, Sendable {
    case day = "日", week = "周", month = "月"
    var id: Self { self }
    private var unit: Calendar.Component {
        switch self { case .day: .day; case .week: .weekOfYear; case .month: .month }
    }

    static var calendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .autoupdatingCurrent
        cal.locale = Locale(identifier: "zh_CN")
        cal.firstWeekday = 2
        cal.minimumDaysInFirstWeek = 4
        return cal
    }

    func interval(at date: Date, offset: Int = 0, calendar: Calendar = Self.calendar) -> DateInterval {
        var cal = calendar
        cal.firstWeekday = 2
        let anchor = cal.date(byAdding: unit, value: offset, to: date) ?? date
        return cal.dateInterval(of: unit, for: anchor) ?? DateInterval(start: anchor, duration: 0)
    }

    func label(_ offset: Int) -> String {
        switch (self, offset) {
        case (.day, 0): "今天"
        case (.day, -1): "昨天"
        case (.day, -2): "前天"
        case (.day, -3): "大前天"
        case (.week, 0): "本周"
        case (.week, -1): "上周"
        case (.week, -2): "上上周"
        case (.month, 0): "本月"
        case (.month, -1): "上月"
        case (.month, -2): "上上月"
        default: "这段时间"
        }
    }
}

// Spoken amounts share the same exact integer conversion as the form. No
// floating-point rounding, negative inference or automatic currency exchange.
enum Yuan {
    static let maximum: Int64 = 9_999_999_999

    static func text(_ fen: Int64) -> String {
        let tail = String(fen % 100)
        return "\(fen / 100)." + (tail.count == 1 ? "0" : "") + tail
    }

    static func display(_ fen: Int64) -> String {
        let base = text(fen)
        return (fen % 100 == 0 ? String(fen / 100) : base) + " 元"
    }

    private static let digits: [Character: Int] =
        ["零":0, "〇":0, "一":1, "二":2, "两":2, "三":3, "四":4, "五":5, "六":6, "七":7, "八":8, "九":9]
    private static let units: [Character: Int] = ["十":10, "百":100, "千":1000]

    static func number(_ text: String) -> Int? {
        if !text.isEmpty && text.count <= 8 && text.utf8.allSatisfy({ (48...57).contains($0) }) { return Int(text) }
        guard (1...12).contains(text.count) else { return nil }
        if text.count == 1, let digit = digits[text.first ?? " "] { return digit }
        var total = 0, lastUnit = 10_000
        var current: Int?
        var zero = false
        for ch in text {
            if let n = digits[ch] {
                if n == 0 {
                    guard lastUnit > 10, lastUnit < 10_000, current == nil, !zero else { return nil }
                    zero = true
                } else {
                    guard current == nil else { return nil }
                    current = n
                }
            } else if let unit = units[ch], unit < lastUnit {
                if current == nil && unit == 10 && lastUnit == 10_000 { current = 1 }
                guard let value = current, !zero || unit * 10 < lastUnit else { return nil }
                total += value * unit
                current = nil
                zero = false
                lastUnit = unit
            } else { return nil }
        }
        if let current {
            if lastUnit > 10 && !zero { return nil }
            total += current
        } else if zero { return nil }
        return total
    }

    private static func fraction(_ text: String) -> Int? {
        let simple = text.replacingOccurrences(of: "毛", with: "角")
        if simple.isEmpty { return nil }
        let parts = simple.components(separatedBy: "角")
        guard parts.count <= 2 else { return nil }
        if parts.count == 2 {
            guard parts[0].count == 1, let tens = number(parts[0]) else { return nil }
            if parts[1].isEmpty { return tens * 10 }
            let cents = parts[1].hasSuffix("分") ? String(parts[1].dropLast()) : parts[1]
            guard cents.count == 1, let ones = number(cents) else { return nil }
            return tens * 10 + ones
        }
        if simple.hasSuffix("分") {
            guard simple.count == 2 else { return nil }
            return number(String(simple.dropLast()))
        }
        guard simple.count <= 2 else { return nil }
        let ns = simple.compactMap { number(String($0)) }
        guard ns.count == simple.count, let tens = ns.first else { return nil }
        return tens * 10 + (ns.count == 2 ? ns[1] : 0)
    }

    static func parse(_ input: String) -> Int64? {
        var s = input.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: .widthInsensitive, locale: Locale(identifier: "zh_CN"))
            .replacingOccurrences(of: "块钱", with: "元")
            .replacingOccurrences(of: "块", with: "元")
            .replacingOccurrences(of: "点", with: ".")
        if s.hasPrefix("¥") { s.removeFirst() }
        guard !s.isEmpty, s.count <= 24, !s.contains(where: \.isWhitespace) else { return nil }
        if s.hasSuffix("元") {
            s.removeLast()
            if s.contains(where: { "元角毛分".contains($0) }) { return nil }
        }
        let yuan: Int
        let cents: Int
        if s.contains(".") {
            let parts = s.components(separatedBy: ".")
            guard parts.count == 2, let value = number(parts[0]),
                  !parts[1].contains(where: { "元角毛分".contains($0) }),
                  parts[1].count <= 2, let tail = fraction(parts[1]) else { return nil }
            yuan = value
            cents = tail
        } else if s.contains("元") {
            let parts = s.components(separatedBy: "元")
            guard parts.count == 2, let value = number(parts[0]), let tail = fraction(parts[1]) else { return nil }
            yuan = value
            cents = tail
        } else if s.hasSuffix("分") || s.hasSuffix("角") || s.hasSuffix("毛") {
            guard let tail = fraction(s) else { return nil }
            yuan = 0
            cents = tail
        } else {
            guard let value = number(s) else { return nil }
            yuan = value
            cents = 0
        }
        let total = Int64(yuan) * 100 + Int64(cents)
        return (1...maximum).contains(total) ? total : nil
    }
}
