import Foundation

// Values come from one read of the confirmed ledger. No titles, notification
// bodies, model calls, mirror requests, or inference about missing purchases.
struct SpendingQuestion: Equatable, Sendable {
    enum Detail: Equatable, Sendable {
        case category
        case brief
        case compare(Int)
        case together(Int)
        case separate(Int)
    }
    let period: BookPeriod
    let offset: Int
    var category: ExpenseKind?
    let detail: Detail

    fileprivate var reference: Int? {
        switch detail {
        case .category: nil
        case .brief: offset - 1
        case .compare(let other), .together(let other), .separate(let other): other
        }
    }

    static func parse(_ phrase: String, periods: [(String, BookPeriod, Int)]) -> LocalCommand {
        let help = LocalCommand.clarify("请说清周期和账本分类，例如「本月餐饮支出多少」「上周支出简报」或「今天比昨天多花了多少钱」。本条未发送到电脑。")
        var tail = phrase.trimmingCharacters(in: CharacterSet(charactersIn: "啊呢呀吗"))
        func consume(_ choices: [String]) -> String? {
            guard let matched = choices.first(where: { tail.hasPrefix($0) }) else { return nil }
            tail.removeFirst(matched.count)
            return matched
        }
        func interval() -> (BookPeriod, Int)? {
            guard let match = periods.first(where: { tail.hasPrefix($0.0) }) else { return nil }
            tail.removeFirst(match.0.count)
            return (match.1, match.2)
        }
        _ = consume(["请问", "请"])
        _ = consume(["帮我", "给我", "替我", "我想知道", "我想", "告诉我", "我"])
        _ = consume(["生成一份", "写一份", "一份", "生成", "做个", "统计一下", "查一下", "看一下", "查看", "查查", "看看", "统计", "对比一下", "对比", "查"])
        guard let (period, offset) = interval() else { return help }
        let relation = consume(["相比", "比", "以及", "和", "与", "跟", "、"])
        var other: Int?
        if relation != nil {
            guard let (unit, index) = interval(), unit == period, index != offset else { return help }
            other = index
        }
        _ = consume(["，", ","])
        _ = consume(["的", "我"])
        let kind = ExpenseKind.allCases.first { tail.hasPrefix($0.rawValue) }
        if let kind {
            tail.removeFirst(kind.rawValue.count)
            _ = consume(["的"])
        }
        func request(_ detail: Detail) -> LocalCommand {
            .spendingReport(.init(period: period, offset: offset, category: kind, detail: detail))
        }
        if ["支出简报", "支出报告", "消费简报", "消费报告"].contains(tail) {
            guard other == nil else { return help }
            return request(.brief)
        }
        let modifier = consume(["总共", "一共", "合计", "合起来", "加起来", "总计", "分别", "各", "都"])
        let direction = consume(["多", "少"])
        let total = ["花了多少钱", "花了多少", "花多少钱", "花多少", "消费多少", "消费了多少", "消费了多少钱",
                     "消费多少钱", "花费多少", "花费了多少", "花费多少钱", "花费了多少钱", "支出多少", "支出了多少",
                     "支出多少钱", "支出了多少钱", "支出是多少", "总支出", "总支出多少", "总支出是多少",
                     "支出合计", "支出统计", "账单", "花销", "花销多少", "花销是多少"]
        let difference = ["支出差多少", "花销差多少", "支出差多少钱", "支出对比", "支出相差多少"].contains(tail)
        guard total.contains(tail) || difference else { return help }
        if let other {
            let comparison = relation == "比" || relation == "相比" || difference
            if comparison {
                guard modifier == nil else { return help }
                return request(.compare(other))
            }
            guard direction == nil else { return help }
            if let modifier, !["分别", "各", "都"].contains(modifier) {
                return request(.together(other))
            }
            if modifier == nil && ["总支出", "支出合计"].contains(tail) { return request(.together(other)) }
            return request(.separate(other))
        }
        guard direction == nil, !difference, modifier != "分别", modifier != "各" else { return help }
        if kind != nil { return request(.category) }
        return .spending(period, offset)
    }

    func intervals(at now: Date, calendar: Calendar = BookPeriod.calendar) -> [DateInterval] {
        ([offset] + [reference].compactMap { $0 }).map { period.interval(at: now, offset: $0, calendar: calendar) }
    }

    func select(_ summary: Spending) -> Spending {
        guard let category else { return summary }
        return Spending(groups: summary.groups.filter { $0.kind == category })
    }

    func answer(_ selected: [Spending]) throws -> String {
        guard selected.count == (reference == nil ? 1 : 2) else { throw BookError.corrupt }
        let current = selected[0]
        let label = period.label(offset)
        func describe(_ data: Spending, _ index: Int) -> String {
            let name = period.label(index) + (index == 0 ? "截至现在" : "")
            let scope = name + (category?.rawValue ?? "")
            guard data.count > 0 else { return "\(scope)暂无记录。" }
            return "\(scope)已记 \(data.count) 笔，\(Yuan.display(data.fen))。"
        }
        var text = describe(current, offset)
        guard let reference else { return text }
        let previous = selected[1]
        text += describe(previous, reference)
        switch detail {
        case .category, .separate: break
        case .together:
            let combined = current.fen.addingReportingOverflow(previous.fen)
            guard !combined.overflow else { throw BookError.corrupt }
            if combined.partialValue > 0 { text += "已记合计 \(Yuan.display(combined.partialValue))。" }
        case .brief, .compare:
            if current.count == 0 || previous.count == 0 {
                text += "记录不足，无法比较。"
            } else if current.fen == previous.fen {
                text += "已记金额相同。"
            } else {
                let more = current.fen > previous.fen
                let delta = abs(current.fen - previous.fen)
                text += "\(label)比\(period.label(reference))\(more ? "多" : "少") \(Yuan.display(delta))"
                if detail == .brief && offset < 0 {
                    var percent = Decimal(delta) * 100 / Decimal(previous.fen)
                    var rounded = Decimal()
                    NSDecimalRound(&rounded, &percent, 2, .plain)
                    let amount = rounded == 0 ? "不足 0.01" : NSDecimalNumber(decimal: rounded).stringValue
                    text += "，环比\(more ? "增加" : "减少")\(amount)%"
                }
                text += "。"
            }
            if detail == .brief, category == nil, let top = current.groups.first {
                let leaders = current.groups.prefix { $0.fen == top.fen }
                if current.groups.count == 1 {
                    text += "全部记在「\(top.kind.rawValue)」分类。"
                } else {
                    text += leaders.count == 1 ? "\(top.kind.rawValue)最多，\(Yuan.display(top.fen))。" :
                        "\(leaders.count) 类并列最高，各 \(Yuan.display(top.fen))。"
                }
            }
            if current.count > 0 && previous.count > 0 && (offset == 0 || reference == 0) {
                text += "当前周期尚未结束。"
            }
        }
        return text
    }
}

// The expanded view and narration share exactly the same amounts and local
// date boundaries. Never re-fetch a possibly newer ledger for the detail.
struct SpendingReport: Identifiable, Equatable, Sendable {
    struct Row: Identifiable, Equatable, Sendable {
        let label: String
        let interval: DateInterval
        let totals: Spending
        var id: Date { interval.start }
    }
    let id = UUID()
    let created: Date
    let timeZone: TimeZone
    let rows: [Row]
    let text: String

    init(_ question: SpendingQuestion, intervals: [DateInterval], groups: [Spending],
         at now: Date, timeZone: TimeZone) throws {
        let offsets = [question.offset] + [question.reference].compactMap { $0 }
        guard offsets.count == intervals.count, offsets.count == groups.count else { throw BookError.corrupt }
        created = now
        self.timeZone = TimeZone(identifier: timeZone.identifier) ?? timeZone
        let selected = groups.map(question.select)
        text = try question.answer(selected)
        rows = offsets.indices.map { i in
            let title = question.period.label(offsets[i]) + (question.category?.rawValue ?? "")
            return Row(label: title, interval: intervals[i], totals: selected[i])
        }
    }
}
