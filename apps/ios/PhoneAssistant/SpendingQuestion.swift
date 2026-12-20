import Foundation

// Values come from one read of the confirmed ledger. No titles, notification
// bodies, model calls, mirror requests, or inference about missing purchases.
struct SpendingQuestion: Equatable, Sendable {
    enum Detail: Equatable, Sendable {
        case pending
        case category
        case brief
        case compare(Int)
        case together(Int)
        case separate(Int)
    }
    let period: BookPeriod
    let offset: Int
    var category: ExpenseKind?
    var channel: ChannelSelection = .all
    let detail: Detail

    fileprivate var reference: Int? {
        switch detail {
        case .category, .pending: nil
        case .brief: offset - 1
        case .compare(let other), .together(let other), .separate(let other): other
        }
    }

    var filter: SpendingFilter { SpendingFilter(channel: channel, category: category) }

    func intervals(at now: Date, calendar: Calendar = BookPeriod.calendar) -> [DateInterval] {
        ([offset] + [reference].compactMap { $0 }).map { period.interval(at: now, offset: $0, calendar: calendar) }
    }

    func select(_ summary: Spending) -> Spending {
        guard let category else { return summary }
        return Spending(groups: summary.groups.filter { $0.kind == category })
    }

    func answer(_ selected: [Spending], coverage: [SpendingCoverage]? = nil) throws -> String {
        let notes = coverage ?? Array(repeating: SpendingCoverage(), count: selected.count)
        guard selected.count == notes.count else { throw BookError.corrupt }
        guard selected.count == (reference == nil ? 1 : 2) else { throw BookError.corrupt }
        let current = selected[0]
        let label = period.label(offset)
        if detail == .pending {
            let review = notes[0].review
            var text = review.count > 0 ? label + "有 " + review.description(channel: channel) + "。" :
                label + channel.spoken + "没有待核对的交易线索。"
            if notes[0].unmarkedReview.count > 0 {
                text += "另有 \(notes[0].unmarkedReview.count) 条线索渠道不明。"
            }
            return text + "只统计手机已收到的线索。"
        }
        func describe(_ data: Spending, _ index: Int, _ position: Int) -> String {
            if channel != .all {
                let periodName = period.label(index)
                let scope = filter.label + "支出"
                let amount = data.count > 0 ?
                    "\(periodName)已确认\(scope) \(data.count) 笔，共 \(Yuan.display(data.fen))。" :
                    "\(periodName)暂无已确认的\(scope)记录。"
                return amount + notes[position].notes(for: filter)
            }
            let name = period.label(index) + (index == 0 ? "截至现在" : "")
            let scope = name + (category?.rawValue ?? "")
            guard data.count > 0 else { return "\(scope)暂无记录。" }
            return "\(scope)已记 \(data.count) 笔，\(Yuan.display(data.fen))。"
        }
        var text = describe(current, offset, 0)
        guard let reference else { return text }
        let previous = selected[1]
        text += describe(previous, reference, 1)
        switch detail {
        case .category, .pending, .separate: break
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
        let offset: Int
        let coverage: SpendingCoverage
        let interval: DateInterval
        let totals: Spending
        var id: Date { interval.start }
    }
    let id = UUID()
    let question: SpendingQuestion
    let created: Date
    let timeZone: TimeZone
    let rows: [Row]
    let text: String

    init(_ question: SpendingQuestion, intervals: [DateInterval], groups: [Spending],
         coverage: [SpendingCoverage], at now: Date, timeZone: TimeZone) throws {
        self.question = question
        let offsets = [question.offset] + [question.reference].compactMap { $0 }
        guard offsets.count == intervals.count, offsets.count == groups.count else { throw BookError.corrupt }
        created = now
        self.timeZone = TimeZone(identifier: timeZone.identifier) ?? timeZone
        let selected = groups.map(question.select)
        text = try question.answer(selected, coverage: coverage)
        rows = offsets.indices.map { i in
            let scope = question.filter.label
            let title = question.period.label(offsets[i]) + (scope.isEmpty ? "" : " · " + scope)
            return Row(label: title, offset: offsets[i], coverage: coverage[i], interval: intervals[i], totals: selected[i])
        }
    }
}
