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
            if ExpenseCommands.isPaymentQuestion(text.filter { !$0.isWhitespace }) {
                return SpendingQuestion.help(for: text)
            }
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

    // Catch unsupported qualifiers too. An incomplete local match must
    // not turn a private question into a model request or a new expense.
    static func isPaymentQuestion(_ text: String, questionMark: Bool = false) -> Bool {
        let payment = ["微信", "支付宝", "银行卡", "刷卡", "现金", "渠道", "银联", "花呗", "信用卡",
                       "借记卡", "储蓄卡", "云闪付", "零钱通", "零钱", "余额宝", "数字人民币"].contains(where: text.contains)
        let pending = ["待核对", "待确认", "未确认", "未核对", "没确认", "没核对", "没有确认", "没有核对"]
            .contains(where: text.contains)
        let money = ["支出", "消费", "扣款", "退款", "账单", "转账", "付款", "支付", "余额", "账目",
                     "花了", "花销", "花费", "花钱", "花多少", "花掉", "花得", "付了", "净额", "交易", "收款",
                     "金额", "扣了", "几块钱", "几笔", "花过", "开销"]
            .contains(where: text.contains)
        if pending && (payment || money || text.contains("线索") || periods.contains(where: { text.hasPrefix($0.0) })) {
            return true
        }
        let question = ["多少", "几笔", "几条", "哪些", "哪笔", "哪一笔", "多少钱", "明细", "合计", "统计",
                        "对比", "比较", "简报", "报告", "总额", "净额", "净支出", "实际支出", "账单",
                        "查询", "查一下", "查查", "算算", "算一下", "总共", "一共", "多钱", "总支出", "总消费",
                        "排名", "最多", "最少", "最大", "最小", "平均", "占比", "排行", "超过", "低于", "高于",
                        "前十", "金额", "几块钱", "总和", "开销"]
            .contains(where: text.contains)
        let dated = periods.contains(where: { text.contains($0.0) })
        if payment && question {
            if money || text.contains("钱") { return true }
            let messaging = ["消息", "个字", "好友", "联系人", "聊天", "表情", "语音", "视频", "图片", "文件"]
                .contains(where: text.contains)
            if dated && !messaging { return true }
        }
        if payment && (money || text.contains("元") || text.contains("块")) &&
            (questionMark || text.hasSuffix("吗") || text.hasSuffix("么") || text.hasSuffix("?") || text.hasSuffix("？")) { return true }
        if payment && ["转账", "余额", "退款", "收款", "退回", "红包", "返现"].contains(where: text.contains) { return true }
        if money && (text.contains("净额") || text.contains("净支出") || text.contains("实际支出")) { return true }
        if payment && money && !text.contains(where: \.isNumber) && !text.contains("元") && !text.contains("块") {
            return dated || text.contains("扣款") || text.contains("消费") || text.contains("交易")
        }
        return false
    }

    static func parse(_ input: String, now: Date, calendar: Calendar) -> LocalCommand? {
        var text = input.trimmingCharacters(in: ends)
            .folding(options: .widthInsensitive, locale: Locale(identifier: "zh_CN"))
        let compact = text.filter { !$0.isWhitespace }
        let asks = ["多少钱","支出多少","花多少","花了多少","消费多少","消费了多少","总支出","账单","花销","支出合计","花费多少","支出统计",
                    "支出简报","支出报告","消费简报","消费报告","支出了多少","花费了多少","支出是多少","差多少","支出对比",
                    "支出明细","消费明细","消费是多少","消费金额","总消费","消费有几笔","消费了几笔","有几笔","支出有几笔",
                    "付了多少","付款多少","扣款多少","支出净额","退款多少"]
        let financial = ["花","付","支出","账单","消费","花销","记账","退款","扣款","扣了"].contains { compact.contains($0) }
        if ["查账单", "查账", "查看支出统计"].contains(compact) { return .spending(.day, 0) }
        if isPaymentQuestion(compact, questionMark: input.hasSuffix("?") || input.hasSuffix("？")) {
            return SpendingQuestion.parse(compact, periods: periods)
        }
        let looksLikeQuery = financial && (asks.contains { compact.contains($0) } ||
            ["扣了多少", "花了几块钱", "消费总额", "支出总额"].contains(where: compact.contains))
        if looksLikeQuery {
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
            let channel = takeChannel(from: &value)
            guard !["明天","后天","上个月","下周","上周","上月","本周","本月"].contains(where: { value.contains($0) }),
                  let (title, fen) = parseItem(value),
                  title.count <= 100 else { return .clarify(hint) }
            if channel != nil && ["微信", "支付宝", "银行卡", "刷卡", "现金"].contains(where: title.contains) {
                return .clarify("请逐笔指定一个支付渠道。没有写入账本或发送到电脑。")
            }
            let label = title.isEmpty ? "日常支出" : title
            output.append(Expense(date: date, title: label, fen: fen, kind: ExpenseKind.infer(label), channel: channel))
        }
        return .expenses(output)
    }

    // Only explicit payment syntax sets a channel. A merchant such as
    // 微信读书 stays a title and must not be used to infer who processed it.
    private static func takeChannel(from value: inout String) -> PaymentChannel? {
        value = value.trimmingCharacters(in: .whitespaces)
        let patterns: [(String, PaymentChannel)] = [
            ("用微信支付", .wechat), ("通过微信支付", .wechat), ("微信支付", .wechat), ("用微信", .wechat),
            ("使用微信支付", .wechat), ("微信付款", .wechat), ("微信付了", .wechat),
            ("用支付宝", .alipay), ("支付宝付款", .alipay), ("支付宝支付", .alipay), ("支付宝付了", .alipay),
            ("用银行卡直付", .bankCard), ("银行卡直付", .bankCard), ("刷卡支付", .bankCard),
            ("用现金支付", .cash), ("现金支付", .cash), ("用现金", .cash)
        ]
        let separated: [(String, PaymentChannel)] = [("微信", .wechat), ("支付宝", .alipay), ("现金", .cash)]
        guard let (prefix, channel) = patterns.first(where: { value.hasPrefix($0.0) }) ?? separated.first(where: { entry in
            guard value.hasPrefix(entry.0), let separator = value.dropFirst(entry.0.count).first else { return false }
            return separator.isWhitespace || separator == ":"
        }) else { return nil }
        value.removeFirst(prefix.count)
        if prefix.hasSuffix("支付") && value.hasPrefix("了") { value.removeFirst() }
        value = value.trimmingCharacters(in: .whitespaces.union(.init(charactersIn: "：:")))
        return channel
    }

    private static func parseItem(_ piece: String) -> (String, Int64)? {
        var value = piece.trimmingCharacters(in: .whitespaces)
        if value.isEmpty { return nil }
        for marker in ["花费了","消费了","花了","支付了","付了","支出","付款","用了","一共"] {
            if value.contains(marker) { value = value.replacingOccurrences(of: marker, with: " ") }
        }
        value = value.replacingOccurrences(of: "支付(?!宝)", with: " ", options: .regularExpression)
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
