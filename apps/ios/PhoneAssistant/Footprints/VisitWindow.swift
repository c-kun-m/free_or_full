import Foundation

/// Absolute bounds keep a chat answer and its map in sync across midnight.
/// All storage queries use [start, end) even though DateInterval.contains
/// would include both boundaries.
struct VisitWindow: Hashable, Sendable {
    enum Unit: String, Hashable, Sendable {
        case day = "日", week = "周", month = "月", year = "年"
        var component: Calendar.Component {
            switch self {
            case .day: .day
            case .week: .weekOfYear
            case .month: .month
            case .year: .year
            }
        }
    }
    let unit: Unit
    let bounds: DateInterval
    let caption: String

    init?(_ unit: Unit, at now: Date, offset: Int = 0, calendar: Calendar = BookPeriod.calendar) {
        guard (-1...1).contains(offset), now.timeIntervalSince1970.isFinite else { return nil }
        var cal = calendar
        cal.firstWeekday = 2
        guard let here = cal.dateInterval(of: unit.component, for: now),
              let anchor = cal.date(byAdding: unit.component, value: offset, to: here.start),
              let bounds = cal.dateInterval(of: unit.component, for: anchor),
              bounds.duration > 0, bounds.duration < 368 * 86_400 else { return nil }
        self.bounds = bounds
        self.unit = unit
        func part(_ date: Date, _ value: Calendar.Component) -> Int { cal.component(value, from: date) }
        let first = bounds.start
        let y = part(first, .year), m = part(first, .month), d = part(first, .day)
        guard (1...9999).contains(y) else { return nil }
        switch unit {
        case .day: caption = "\(y)年\(m)月\(d)日"
        case .month: caption = "\(y)年\(m)月"
        case .year: caption = "\(y)年"
        case .week:
            let last = bounds.end.addingTimeInterval(-1)
            let endYear = part(last, .year)
            let yearPrefix = endYear == y ? "" : "\(endYear)年"
            caption = "\(y)年\(m)月\(d)日 – \(yearPrefix)\(part(last, .month))月\(part(last, .day))日"
        }
    }

    func shifted(by amount: Int, now: Date = Date(), calendar: Calendar = BookPeriod.calendar) -> Self? {
        guard amount == -1 || amount == 1 else { return nil }
        // Use the exact boundary, even if the phone changed time zones.
        let next = amount == -1 ? bounds.start.addingTimeInterval(-1) : bounds.end
        guard let window = VisitWindow(unit, at: next, calendar: calendar), window.bounds.start <= now else { return nil }
        return window
    }

    static let choices: [(name: String, unit: Unit, offset: Int)] = [
        ("今天", .day, 0), ("昨天", .day, -1), ("本周", .week, 0), ("上周", .week, -1),
        ("本月", .month, 0), ("上月", .month, -1), ("今年", .year, 0), ("去年", .year, -1)
    ]
}

struct VisitRecapQuery: Equatable, Sendable {
    enum Focus: Equatable, Sendable { case cities, places, summary, history(VisitHistoryQuery) }
    let window: VisitWindow
    let focus: Focus

    // Keep questions anchored. A time-qualified question must not silently
    // become a lifetime count, an expense query or an online map search.
    private static let periods: [(String, VisitWindow.Unit, Int)] = [
        ("今天", .day, 0), ("昨天", .day, -1),
        ("这周", .week, 0), ("本周", .week, 0), ("这个星期", .week, 0),
        ("上周", .week, -1), ("上星期", .week, -1), ("上个星期", .week, -1),
        ("本月", .month, 0), ("这个月", .month, 0), ("上月", .month, -1), ("上个月", .month, -1),
        ("今年", .year, 0), ("去年", .year, -1)
    ]
    static func parse(_ text: String, now: Date = Date(), calendar: Calendar = BookPeriod.calendar) -> Self? {
        guard text.count < 64 else { return nil }
        var phrase = text
        for prefix in ["帮我看看", "帮我查一下", "帮我查", "回顾一下", "回顾", "查一下", "看看", "查看", "打开"]
            where phrase.hasPrefix(prefix) {
            phrase.removeFirst(prefix.count)
            break
        }
        if phrase.hasPrefix("我") { phrase.removeFirst() }
        guard let (period, unit, offset) = periods.first(where: { phrase.hasPrefix($0.0) }),
              let window = VisitWindow(unit, at: now, offset: offset, calendar: calendar) else { return nil }
        phrase.removeFirst(period.count)
        if phrase.hasPrefix("我") { phrase.removeFirst() }
        if phrase.hasPrefix("的") { phrase.removeFirst() }
        if ["足迹", "足迹地图", "到访记录", "足迹回顾", "城市足迹"].contains(phrase) {
            return Self(window: window, focus: .summary)
        }
        for prefix in ["总共", "一共", "都"] where phrase.hasPrefix(prefix) { phrase.removeFirst(prefix.count) }
        if let history = VisitHistoryQuery.parse(phrase) {
            return Self(window: window, focus: .history(history))
        }
        guard let verb = ["去过了", "到访过", "到访了", "去过", "去了", "到过"].first(where: phrase.hasPrefix) else { return nil }
        phrase.removeFirst(verb.count)
        if ["哪些城市", "哪几座城市", "几个城市", "多少个城市", "多少城市", "几座城市", "多少座城市"].contains(phrase) {
            return Self(window: window, focus: .cities)
        }
        if ["哪些店", "哪些店铺", "几家店", "多少家店", "哪些收藏地点", "几个收藏地点", "哪些收藏的店"].contains(phrase) {
            return Self(window: window, focus: .places)
        }
        if ["哪里", "哪些地方", "哪些地点", "哪儿"].contains(phrase) {
            return Self(window: window, focus: .summary)
        }
        return nil
    }

    static func needsClarification(_ text: String) -> Bool {
        let target = ["去过哪些", "去了哪些", "我去过的", "到访过哪些", "我的足迹", "足迹回顾", "足迹地图",
                      "去过几座", "去过多少座", "去过多少个城市", "去了几座", "打卡过哪些城市", "点亮了哪些城市",
                      "到访记录", "去过几家", "去了几家", "我去过哪里", "我去了哪里", "的足迹", "去过的城市",
                      "收藏了哪些店", "收藏了哪些地方", "收藏过哪些店", "访问了哪些城市", "点亮了几座",
                      "去了多少座", "去过几个城市", "去了几个城市", "去过多少家店", "去了多少家店"]
        let named = (text.contains("几次") || text.contains("多少次")) &&
            ["去过", "去了", "到访过"].contains(where: text.contains)
        guard named || target.contains(where: text.contains) else { return false }
        return periods.contains(where: { text.contains($0.0) }) ||
            ["最近", "过去", "前天", "上上", "前年", "个月", "月份", "这几天"].contains(where: text.contains) ||
            text.contains(where: \.isNumber) && (text.contains("月") || text.contains("年") || text.contains("天"))
    }
}

extension TrailSnapshot {
    // Shop visits with a city are already in that city's total. Include
    // visits without a known city exactly once. Never count notes-only saves.
    var visitCount: Int {
        cities.reduce(0) { $0 + $1.count } + spots.lazy.filter { $0.spot.city == nil }.reduce(0) { $0 + $1.visits }
    }
}
