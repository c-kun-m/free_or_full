import CryptoKit
import Foundation

// A Shortcut chooses the source. Neither that value nor the displayed
// notification title authenticates a purchase. Every match needs review.
enum PaymentSource: String, CaseIterable, Sendable, Identifiable {
    case wechat, bank
    var id: Self { self }
    var label: String { self == .wechat ? "微信" : "银行 App" }
}

enum PaymentDirection: String, Sendable { case debit, refund }

struct PaymentSignal: Sendable {
    let source: PaymentSource
    var title: String = ""
    var subtitle: String = ""
    var body: String
    var notifiedAt: Date?
    var deliveryID: String?

    // Optional upstream delivery key only. Do not fingerprint the body, a card
    // number or a rounded (time, amount) pair. Two real purchases may coincide.
    var deliveryKey: String? {
        guard let deliveryID, deliveryID.utf8.count == 36,
              let key = UUID(uuidString: deliveryID) else { return nil }
        return Data(SHA256.hash(data: Data((source.rawValue + "/" + key.uuidString).utf8))).base64EncodedString()
    }
}

struct PaymentMatch: Equatable, Sendable {
    let direction: PaymentDirection
    let fen: Int64
    let isWeChat: Bool
}

enum PaymentParse: Equatable, Sendable {
    case ignored, missingAmount, ambiguous, candidate(PaymentMatch)
}

// Distinguish setup failures from ordinary non-payment messages. Only this
// classification may reach the UI and counters, never the source fields.
enum PaymentInspection: Equatable, Sendable {
    case missingBody, headerMismatch
    case parsed(PaymentParse)
}

enum PaymentFilter {
    private static let debit = #"实付款?(?:金额)?|实际(?:支付|付款)|已成功支付|已付款|已支付|支付成功|付款成功|扣款成功|成功扣款|已扣款|消费(?:支出|金额|成功)?|支出(?:金额)?|扣款(?:金额)?"#
    private static let refund = #"退款成功|已退款|退款到账|退款已到账|成功退款"#
    private static let completed = #"已成功支付|已付款|已支付|支付成功|付款成功|扣款成功|成功扣款|已扣款|消费成功"#
    // A thousands separator needs both an explicit renminbi prefix and
    // a yuan suffix. Match *all* groups before normalizing any commas.
    private static let grouped = #"人民币\s*+(?:¥\s*+)?([1-9][0-9]{0,2}(?:,[0-9]{3}){1,2}(?:\.[0-9]{1,2})?)\s*+元"#
    private static let prefixed = #"(?:(?:人民币|CNY)\s*+(?:¥\s*+)?|¥\s*+)([0-9]{1,8}(?:\.[0-9]{1,2})?)(?:[\t\p{Zs}]*+元)?"#
    private static let suffixed = #"([0-9]{1,8}(?:\.[0-9]{1,2})?)\s*+元"#
    // Require a complete field. A partial price, range, exchange rate,
    // malformed decimal or coupon amount is not a debit.
    private static let tail = #"[\t\p{Zs}]*+(?=$|[\r\n。!()]|[,;](?!\s*+[,;.0-9])|可用余额|账户余额|当前余额|余额|商户[:名]|交易时间)"#
    private static func expression(_ extra: String) -> NSRegularExpression {
        let verbs = "(\(debit)|\(refund)\(extra))"
        // Whitespace belongs to a single field. Splitting a long blank
        // run across two optional matches causes quadratic backtracking.
        return try! NSRegularExpression(pattern: verbs + #"\s*+(?:[:为]\s*+)?"# +
            "(?>\(grouped)|\(prefixed)|\(suffixed))" + tail)
    }
    private static let ordinary = expression("")
    private static let successful = expression("|支付金额|付款金额|交易金额")
    private static let refunded = expression("|退款金额")
    private static let forbidden = [
        "验证码", "校验码", "动态码", "动态口令", "密码", "安全码", "请勿泄露", "OTP", "PASSWORD",
        "累计消费", "共消费", "本月消费", "本周消费", "总支出", "支付汇总", "消费统计", "消费汇总",
        "累计支出", "本月支出", "本周支出", "总消费", "消费总额", "合计消费", "合计支出",
        "未完成", "未执行", "未能", "未成功", "不会", "拒绝", "尝试", "可能", "需扣款", "将自动", "确认扣款", "是否消费",
        "每消费", "单笔消费满", "下笔消费", "请确认", "请核实", "预约扣款", "尚未", "即刻扣款", "将扣款",
        "是否已", "拟扣款", "撤回", "即刻消费", "下次消费",
        "VERIFICATION", "HTTP:", "HTTPS:", "WWW.", "链接", "点击领取", "立减金", "返现", "满减", "领券",
        "支付满", "消费满", "优惠活动", "抽奖", "积分兑换", "最高可", "未支付", "未付款", "待支付", "待付款",
        "待扣款", "未扣款", "付款中", "处理中", "预计", "即将", "将于", "失败", "取消", "撤销", "冲正",
        "预授权", "冻结", "请支付", "请付款", "待确认", "申请退款", "退款中", "退款申请", "收款", "收钱",
        "转账", "红包", "提现", "充值", "还款", "入账通知", "存入", "收入", "美元", "$", "港币",
        "港元", "欧元", "€", "日元", "日圆", "英镑", "外币", "澳门元", "澳元", "澳大利亚元",
        "加元", "韩元", "新台币", "新加坡元", "泰铢", "瑞士法郎", "卢布", "新西兰元"
    ]
    private static let foreign = try! NSRegularExpression(
        pattern: #"(?<![A-Z])(?:USD|HKD|EUR|JPY|GBP|AUD|CAD|KRW|SGD|TWD|THB|CHF|NZD|MOP|RUB)(?![A-Z])"#)
    // Qualify the *action*. "如需帮助" at the end of a real notice is
    // different from "如需消费". Summaries cannot identify a single debit.
    private static let notAPayment = try! NSRegularExpression(
        pattern: #"(?:没(?:有)?|未|暂不|无法|拒绝|正在(?:申请)?|应|免|请勿|可|建议|准备|计划|将(?:要|会)?|拟|待|需(?:要)?|如需|每笔?|累计|合计|总计|共计?|(?:本|上|下|今|昨)(?:日|天|周|月|年)度?(?:累计|合计|共)?)(?:支付|付款|扣款|支出|消费|实付|退款)"#)
    private static let excluded = try! NSRegularExpression(
        pattern: forbidden.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|"))
    private static let paidStatus = try! NSRegularExpression(pattern: completed)
    private static let refundStatus = try! NSRegularExpression(pattern: refund)
    private static let debitStatus = try! NSRegularExpression(pattern: debit)
    private static let wechatHeaders: Set<String> = ["微信支付", "微信支付凭证", "微信支付通知", "微信支付助手"]
    // A bank app may mention WeChat in an unrelated merchant or support
    // message. Only suggest a channel from a labelled field or payment verb.
    private static let bankWeChat = try! NSRegularExpression(
        pattern: #"(?:(?:^|[\s,;。!()])(?:交易渠道|支付渠道|渠道|支付方式|付款方式|交易方式)\s*+(?:[:为]\s*+)?微信(?:支付)?|(?:^|[\r\n,;。!()])[\t\p{Zs}]*+微信支付)(?=$|[\s,;。!()]|消费|支出|扣款|退款|已扣款|实付)|(?:在|通过|经由|使用)微信支付(?=消费|支出|扣款|退款|已扣款|实付)"#)
    private static let competingChannel = try! NSRegularExpression(
        pattern: #"(?:交易渠道|支付渠道|渠道|支付方式|付款方式|交易方式)\s*+(?:[:为]\s*+)?(?:支付宝|银联|云闪付|现金|银行卡直付)"#)

    static func parse(_ input: PaymentSignal) -> PaymentParse {
        guard case .parsed(let result) = inspect(input) else { return .ignored }
        return result
    }

    static func inspect(_ input: PaymentSignal) -> PaymentInspection {
        let parts = [input.title, input.subtitle, input.body]
        guard parts.allSatisfy({ $0.utf8.count <= 2_048 }),
              parts.reduce(0, { $0 + $1.utf8.count }) <= 2_048 else { return .parsed(.ignored) }
        let fields = parts.map {
            $0.folding(options: .widthInsensitive, locale: Locale(identifier: "zh_CN"))
                .uppercased().trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !fields[2].isEmpty else { return .missingBody }
        if input.source == .wechat && !fields.prefix(2).contains(where: wechatHeaders.contains) {
            return .headerMismatch
        }
        return .parsed(classify(fields.joined(separator: "\n"), source: input.source))
    }

    private static func classify(_ text: String, source: PaymentSource) -> PaymentParse {
        let compact = text.filter { !$0.isWhitespace }
        let all = NSRange(text.startIndex..., in: text)
        let words = NSRange(compact.startIndex..., in: compact)
        guard !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .format }),
              excluded.firstMatch(in: compact, range: words) == nil,
              foreign.firstMatch(in: text, range: all) == nil,
              notAPayment.firstMatch(in: compact, range: words) == nil else {
            return .ignored
        }
        let hasRefund = text.contains("退款")
        let status = hasRefund ? refundStatus : debitStatus
        guard status.firstMatch(in: text, range: all) != nil else { return .ignored }

        // A free-standing "transaction amount" could be an unpaid order,
        // authorization, balance or refund. Require an affirmative status.
        let paid = paidStatus.firstMatch(in: text, range: all) != nil
        guard !hasRefund || !paid else { return .ambiguous }
        let pattern = hasRefund ? refunded : (paid ? successful : ordinary)
        let hits = pattern.matches(in: text, range: all)
        guard !hits.isEmpty else { return .missingAmount }
        guard hits.count == 1, let hit = hits.first,
              let verb = Range(hit.range(at: 1), in: text),
              let slot = (2..<hit.numberOfRanges).first(where: { hit.range(at: $0).location != NSNotFound }),
              let range = Range(hit.range(at: slot), in: text),
              let fen = Yuan.parse(String(text[range]).replacingOccurrences(of: ",", with: "")),
              text[verb].contains("退款") == hasRefund else { return .ambiguous }
        let identified = source == .wechat || bankWeChat.firstMatch(in: text, range: all) != nil
        let wechat = identified && competingChannel.firstMatch(in: text, range: all) == nil
        return .candidate(.init(direction: hasRefund ? .refund : .debit, fen: fen, isWeChat: wechat))
    }
}
