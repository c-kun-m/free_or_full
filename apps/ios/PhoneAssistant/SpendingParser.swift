import Foundation

/// A closed grammar for local ledger questions. Match a whole question, never
/// remove unknown constraints in order to produce a plausible larger total.
private struct SpendingParser {
    var tail: String
    let periods: [(String, BookPeriod, Int)]

    private static let channels: [(String, ChannelSelection)] = [
        ("微信支付", .only(.wechat)), ("微信", .only(.wechat)),
        ("支付宝", .only(.alipay)), ("银行卡直接支付", .only(.bankCard)),
        ("银行卡直付", .only(.bankCard)), ("刷卡", .only(.bankCard)),
        ("现金支付", .only(.cash)), ("现金", .only(.cash)),
        ("其他渠道", .only(.other)), ("未标注渠道", .unmarked), ("渠道未标注", .unmarked)
    ]
    private static let totals: Set<String> = [
        "花了多少钱", "花了多少", "花多少钱", "花多少", "消费多少", "消费了多少", "消费了多少钱",
        "消费多少钱", "消费是多少", "消费金额", "消费金额是多少", "总消费", "总消费是多少",
        "花费多少", "花费了多少", "花费多少钱", "花费了多少钱", "支出多少", "支出了多少",
        "支出多少钱", "支出了多少钱", "支出是多少", "总支出", "总支出多少", "总支出是多少",
        "支出合计", "支出统计", "账单", "花销", "花销多少", "花销是多少", "支付了多少",
        "付了多少", "付了多少钱", "支付了多少钱", "付款多少", "付款多少钱", "扣款多少",
        "支出明细", "消费明细", "支出有几笔", "消费有几笔", "消费了几笔", "有几笔支出", "有几笔消费",
        "有多少笔支出", "有多少笔消费", "消费了多少笔", "支出多少笔", "消费多少笔", "花了几笔",
        "花了几块钱", "扣了多少钱", "扣了多少", "花掉了多少钱", "花掉多少钱", "总金额是多少",
        "支付金额", "支付金额是多少", "付款金额", "消费总额", "支出总额", "支出总额是多少", "消费总额是多少",
        "支付几笔", "支付了几笔", "支付了多少笔", "支出了几笔", "支出了多少笔", "付了几笔", "付了多少笔",
        "花了几笔钱", "用了多少钱", "消费记录", "支出记录", "花了多少元"
    ]
    private static let pending: Set<String> = [
        "待核对", "待确认", "未核对", "未确认", "没确认", "没核对", "没有确认", "没有核对",
        "还没确认", "还没核对", "还没有确认", "还没有核对", "尚未确认", "尚未核对",
        "待核对的消费", "待核对的支出", "待核对的扣款", "待核对的交易", "待核对的线索",
        "待确认的消费", "待确认的支出", "待确认的扣款", "待确认的交易", "待确认的线索",
        "未确认的消费", "未确认的支出", "未核对的消费", "未核对的支出", "待核对记录"
    ]

    @discardableResult
    private mutating func consume(_ choices: [String]) -> String? {
        guard let matched = choices.first(where: { tail.hasPrefix($0) }) else { return nil }
        tail.removeFirst(matched.count)
        return matched
    }

    private mutating func interval() -> (BookPeriod, Int)? {
        guard let match = periods.first(where: { tail.hasPrefix($0.0) }) else { return nil }
        tail.removeFirst(match.0.count)
        return (match.1, match.2)
    }

    private mutating func channel(beforePeriod: Bool = false) -> ChannelSelection? {
        var value = tail
        if let prefix = ["使用", "通过", "用", "在"].first(where: value.hasPrefix) {
            value.removeFirst(prefix.count)
        }
        guard let match = Self.channels.first(where: { value.hasPrefix($0.0) }) else { return nil }
        value.removeFirst(match.0.count)
        if !beforePeriod && (match.1 == .only(.wechat) || match.1 == .only(.alipay)) &&
            (value.hasPrefix("上") || value.hasPrefix("里")) {
            value.removeFirst()
        }
        if match.0.hasSuffix("支付") && ["了多少", "了多少钱", "多少", "多少钱", "金额", "金额是多少",
                                      "了几笔", "几笔", "了多少笔"].contains(value) {
            value = "支付" + value
        }
        tail = value
        consume(["的"])
        return match.1
    }

    private mutating func scope() -> SpendingFilter {
        let first = channel()
        let kind = ExpenseKind.allCases.first { tail.hasPrefix($0.rawValue) }
        if let kind {
            tail.removeFirst(kind.rawValue.count)
            consume(["的"])
        }
        return SpendingFilter(channel: first ?? channel() ?? .all, category: kind)
    }

    private mutating func pendingQuestion(_ filter: SpendingFilter) -> ChannelSelection? {
        guard filter.category == nil else { return nil }
        var copy = self
        copy.consume(["还有哪些", "有哪些", "还有几笔", "有几笔", "还有多少笔", "有多少笔",
                      "还有几条", "有几条", "还有多少条", "有多少条", "哪些", "还有什么", "有什么"])
        let channel = filter.channel == .all ? copy.channel() ?? .all : filter.channel
        copy.consume(["消费", "扣款", "交易", "支出", "线索", "账单"])
        return Self.pending.contains(copy.tail) ? channel : nil
    }

    mutating func parse() -> LocalCommand {
        let help = SpendingQuestion.help(for: tail)
        if consume(["小管家"]) != nil { consume(["，", ",", "。"]) }
        consume(["请问", "请"])
        consume(["帮我", "给我", "替我", "我想知道", "我想", "告诉我", "我"])
        consume(["生成一份", "写一份", "一份", "生成", "做个", "统计一下", "查询一下", "查一下", "看一下",
                 "查看", "查查", "看看", "统计", "对比一下", "对比", "查询", "查"])
        let leading = channel(beforePeriod: true)
        guard let (period, offset) = interval() else { return help }
        consume(["，", ","])
        consume(["的", "我"])
        var filter = scope()
        if let leading {
            guard filter.channel == .all else { return help }
            filter.channel = leading
        }
        if let selection = pendingQuestion(filter) {
            // At present only WeChat is explicitly identified in a notification.
            guard selection == .all || selection == .only(.wechat) || selection == .unmarked else {
                return .clarify("待核对线索只能区分微信和渠道不明。可以问「今天有哪些消费没确认」。本条未发送到电脑。")
            }
            return .spendingReport(.init(period: period, offset: offset, channel: selection, detail: .pending))
        }

        let relation = consume(["相比", "比", "以及", "和", "与", "跟", "、"])
        var other: Int?
        if relation != nil {
            guard let (unit, index) = interval(), unit == period, index != offset else { return help }
            other = index
            consume(["，", ","])
            consume(["的", "我"])
            let second = scope()
            if filter == SpendingFilter() { filter = second }
            else if second != SpendingFilter(), second != filter { return help }
        }
        func request(_ detail: SpendingQuestion.Detail) -> LocalCommand {
            .spendingReport(.init(period: period, offset: offset, category: filter.category,
                                  channel: filter.channel, detail: detail))
        }
        if ["支出简报", "支出报告", "消费简报", "消费报告"].contains(tail) {
            guard other == nil else { return help }
            return request(.brief)
        }
        let modifier = consume(["总共", "一共", "合计", "合起来", "加起来", "总计", "分别", "各", "都", "共"])
        if modifier != nil, filter == SpendingFilter() { filter = scope() }
        let direction = consume(["多", "少"])
        let difference = ["支出差多少", "花销差多少", "支出差多少钱", "支出对比", "支出相差多少"].contains(tail)
        let shortPayment = filter.channel != .all && ["支付多少", "支付多少钱", "多少钱", "支出", "消费",
                                                      "几笔", "有几笔", "有多少笔"].contains(tail)
        guard Self.totals.contains(tail) || shortPayment || difference else { return help }
        if let other {
            if relation == "比" || relation == "相比" || difference {
                guard modifier == nil else { return help }
                return request(.compare(other))
            }
            guard direction == nil else { return help }
            if let modifier, !["分别", "各", "都"].contains(modifier) { return request(.together(other)) }
            if modifier == nil && ["总支出", "支出合计", "总消费"].contains(tail) { return request(.together(other)) }
            return request(.separate(other))
        }
        guard direction == nil, !difference, modifier != "分别", modifier != "各" else { return help }
        return filter == SpendingFilter() ? .spending(period, offset) : request(.category)
    }
}

extension SpendingQuestion {
    static func help(for phrase: String) -> LocalCommand {
        let reason: String
        if ["退款", "退回", "退货", "扣除", "净额", "净支出", "实际支出"].contains(where: phrase.contains) {
            reason = "退款线索还没和原支出核销，无法计算净额。可问「今天微信花了多少钱」查看已确认扣款。"
        } else if phrase.contains("银行卡") && !phrase.contains("银行卡直") {
            reason = "银行卡扣款也可能来自微信。要查直接刷卡的记录，请问「本月银行卡直付支出多少」。"
        } else {
            reason = "请指定周期、一个渠道或账本分类，例如「本月微信餐饮支出多少」或「今天有哪些消费没确认」。"
        }
        return .clarify(reason + "本条未发送到电脑。")
    }

    static func parse(_ phrase: String, periods: [(String, BookPeriod, Int)]) -> LocalCommand {
        let tail = phrase.trimmingCharacters(in: CharacterSet(charactersIn: "啊呢呀吗"))
        var parser = SpendingParser(tail: tail, periods: periods)
        return parser.parse()
    }
}
