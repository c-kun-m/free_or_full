import Foundation

enum LocalCommand: Equatable, Sendable {
    case activity(DayActivity)
    case activityReport(ActivityQuery)
    case changeAgenda(AgendaChange)
    case agenda(AgendaItem)
    case upcoming(Int)
    case expenses([Expense])
    case correct(ExpenseCorrection)
    case spending(BookPeriod, Int)
    case spendingReport(SpendingQuestion)
    case clarify(String)

    var buttonLabel: String {
        switch self {
        case .activity: "核对事项"
        case .activityReport: "本机统计"
        case .changeAgenda: "核对行程变更"
        case .agenda: "核对行程"
        case .upcoming: "查看行程"
        case .expenses: "核对支出"
        case .correct: "更正支出"
        case .spending, .spendingReport: "本机查账"
        case .clarify: "查看提示"
        }
    }

    // The same recognizer handles typed messages and transcribed speech.
    // It never calls a model, writes to disk or grants an authorization.
    static func parse(_ original: String, now: Date = Date(), calendar: Calendar = BookPeriod.calendar) -> Self? {
        let text = original.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.count > 512 {
            if ExpenseCommands.explicit(text) { return .clarify("请把账目分成几组输入，每次最多 10 笔。") }
            return nil
        }
        if let edit = AgendaChange.parse(text, now: now, calendar: calendar) { return edit }
        if let activity = ActivityCommands.parse(text, now: now, calendar: calendar) { return activity }
        if let correction = ExpenseCorrection.parse(text) { return correction }
        if let agenda = AgendaCommands.parse(text, now: now, calendar: calendar) { return agenda }
        return ExpenseCommands.parse(text, now: now, calendar: calendar)
    }
}

private enum ExpenseCommands {
    static let leads = ["帮我记一笔账","帮我记一下","帮我记一笔","帮我记账","记一笔账","记一笔","记个账","记一下","记录支出","记账","支出","消费","花了","花掉"]
    static let periods: [(String, BookPeriod, Int)] = [
        ("这个星期",.week,0), ("上个星期",.week,-1), ("这星期",.week,0), ("这个月",.month,0), ("上个月",.month,-1),
        ("今天",.day,0), ("今日",.day,0), ("昨天",.day,-1), ("昨日",.day,-1), ("前天",.day,-2),
        ("本周",.week,0), ("这周",.week,0), ("上周",.week,-1), ("本月",.month,0), ("这月",.month,0), ("上月",.month,-1)
    ]
    static let hint = "请核对支出和金额，例如「午饭 25 元，地铁 3 元」。支持人民币，最多两位小数。本条未发送到电脑。"
    private static let amountChars = "0123456789.零〇一二两三四五六七八九十百千点元块钱角毛分¥"
    private static let separators = CharacterSet(charactersIn: "，,、；;。\n")
    private static let ends = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "。？！?!"))

    static func explicit(_ s: String) -> Bool {
        let head = String(s.prefix(32))
        return leads.contains { head.hasPrefix($0) } || ["花了","付款","已支付","支出","消费了"].contains { head.contains($0) }
    }

    static func parse(_ input: String, now: Date, calendar: Calendar) -> LocalCommand? {
        var text = input.trimmingCharacters(in: ends)
            .folding(options: .widthInsensitive, locale: Locale(identifier: "zh_CN"))
        let compact = text.filter { !$0.isWhitespace }
        let asks = ["多少钱","支出多少","花多少","花了多少","消费多少","消费了多少","总支出","账单","花销","支出合计","花费多少","支出统计",
                    "支出简报","支出报告","消费简报","消费报告","支出了多少","花费了多少","支出是多少","差多少","支出对比"]
        let financial = ["花","付","支出","账单","消费","花销","记账","退款"].contains { compact.contains($0) }
        if ["查账单", "查账", "查看支出统计"].contains(compact) { return .spending(.day, 0) }
        let looksLikeQuery = financial && asks.contains { compact.contains($0) }
        if looksLikeQuery {
            if ["微信", "支付宝", "银行卡"].contains(where: { compact.contains($0) }) {
                return .clarify("账本还不能按支付渠道筛选。可改问「本月交通支出多少」。本条未发送到电脑。")
            }
            if ["预算","预计","如果","大概会","应该","怎么","导入","分析","提醒"].contains(where: { compact.contains($0) }) {
                return nil
            }
            // Every part of the requested scope must be accounted for. An
            // unknown item or second date must never produce a grand total.
            return SpendingQuestion.parse(compact, periods: periods)
        }

        let led = explicit(text)
        let unitPattern = #"[0-9零〇一二两三四五六七八九十百千]\s*[元块]"#
        let moneySignal = text.range(of: unitPattern, options: .regularExpression) != nil || text.contains("¥")
        if ["怎么","帮我分析","如果","预计","打算","大概","提醒","查询","比如","多少钱","能不能","还剩","预算","计划","为什么","多少钱的"].contains(where: { compact.contains($0) }) {
            if led { return .clarify(hint) }
            return nil
        }
        let inferred = ExpenseKind.infer(text)
        let abbreviated = inferred != .other && compact.count <= 70 &&
            compact.range(of: #"[0-9]$"#, options: .regularExpression) != nil
        guard led || moneySignal || abbreviated else { return nil }
        if ["收入","工资","退款","转入","报销","人民币以外","美元","美金","港元","日元","欧元","英镑","$","€","-","−","负","%","折","至","大约"].contains(where: { text.contains($0) }) {
            return .clarify("目前只记录明确的人民币支出。未写入账本或发送到电脑。")
        }
        if let first = leads.first(where: { text.hasPrefix($0) }) { text.removeFirst(first.count) }
        text = text.trimmingCharacters(in: separators.union(CharacterSet(charactersIn: " :：")))
        var reference = now
        if let (key, period, offset) = periods.first(where: { text.hasPrefix($0.0) }) {
            guard period == .day else { return .clarify("请给支出指定到某一天，例如「昨天晚餐三十元」。") }
            reference = calendar.date(byAdding: .day, value: offset, to: now) ?? now
            text.removeFirst(key.count)
        }
        let pieces = text.components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !pieces.isEmpty, pieces.count <= 10 else { return .clarify(hint) }
        var output: [Expense] = []
        for piece in pieces {
            var value = piece
            var date = reference
            if let (key, period, offset) = periods.first(where: { value.hasPrefix($0.0) }) {
                guard period == .day else { return .clarify(hint) }
                date = calendar.date(byAdding: .day, value: offset, to: now) ?? now
                value.removeFirst(key.count)
            }
            guard !["明天","后天","上个月","下周","上周","上月","本周","本月"].contains(where: { value.contains($0) }),
                  let (title, fen) = parseItem(value),
                  title.count <= 100 else { return .clarify(hint) }
            let label = title.isEmpty ? "日常支出" : title
            output.append(Expense(date: date, title: label, fen: fen, kind: ExpenseKind.infer(label)))
        }
        return .expenses(output)
    }

    private static func parseItem(_ piece: String) -> (String, Int64)? {
        var value = piece.trimmingCharacters(in: .whitespaces)
        if value.isEmpty { return nil }
        for marker in ["花费了","消费了","花了","付了","支付了","支付","支出","付款","用了","一共"] {
            if value.contains(marker) { value = value.replacingOccurrences(of: marker, with: " ") }
        }
        value = value.trimmingCharacters(in: .whitespaces)
        // Peel a single amount from the end or a currency-marked prefix.
        // Do not merge two numbers or silently drop unparsed items.
        let suffix = String(value.reversed().prefix(while: { amountChars.contains($0) || $0.isWhitespace }).reversed())
        let prefix = String(value.prefix(while: { amountChars.contains($0) || $0.isWhitespace }))
        for (raw, first) in [(suffix, false), (prefix, true)] where !raw.isEmpty {
            if first && !raw.contains(where: { "元块¥".contains($0) }) { continue }
            var token = raw.trimmingCharacters(in: .whitespaces)
            for unit in ["元","块","角","分","毛"] { token = token.replacingOccurrences(of: " " + unit, with: unit) }
            guard let amount = Yuan.parse(token) else { continue }
            let rest = first ? String(value.dropFirst(raw.count)) : String(value.dropLast(raw.count))
            let title = rest.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "：:")))
            if title.contains(where: { $0.isNumber && $0.isASCII }) || title.contains("元") ||
               title.contains("块") || title.contains("¥") || title.contains("点钟") { continue }
            return (title, amount)
        }
        return nil
    }
}
