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

enum PaymentFilter {
    // Narrow, affirmative templates. Never scan for "the largest number".
    private static let debit = #"实付款?(?:金额)?|实际(?:支付|付款)|已成功支付|已付款|已支付|支付成功|付款成功|扣款成功|成功扣款|已扣款|消费(?:支出|金额)?|支出|扣款(?:金额)?"#
    private static let refund = #"退款成功|已退款|退款到账|退款已到账|成功退款"#
    // Commit to the unit when present. Otherwise a negative suffix check on
    // "¥10元起" can backtrack to "¥10" and accept the price of a promotion.
    private static let amount = #"(?>(?:(?:人民币|CNY)\s*¥?|¥)\s*([0-9]{1,8}(?:\.[0-9]{1,2})?)\s*元?|([0-9]{1,8}(?:\.[0-9]{1,2})?)\s*元)(?!\s*(?:[0-9A-Z.%]|,[0-9]|万|亿|整点|起|折|券|减|立减|以上|以下|可享|返|送))"#
    private static let pattern = try! NSRegularExpression(
        pattern: "(\(debit)|\(refund))" + #"\s*[:为]?\s*"# + amount)
    private static let forbidden = [
        "验证码", "校验码", "动态码", "动态口令", "密码", "安全码", "请勿泄露", "OTP", "PASSWORD",
        "累计消费", "共消费", "本月消费", "本周消费", "总支出", "支付汇总", "消费统计", "消费汇总",
        "未成功", "是否已", "拟扣款", "撤回", "即刻消费", "下次消费",
        "VERIFICATION", "HTTP:", "HTTPS:", "WWW.", "链接", "点击领取", "立减金", "返现", "满减", "领券",
        "支付满", "消费满", "优惠活动", "抽奖", "积分兑换", "最高可", "未支付", "未付款", "待支付", "待付款",
        "待扣款", "未扣款", "付款中", "处理中", "预计", "即将", "将于", "失败", "取消", "撤销", "冲正",
        "预授权", "冻结", "请支付", "请付款", "待确认", "申请退款", "退款中", "退款申请", "收款", "收钱",
        "转账", "红包", "提现", "充值", "还款", "入账通知", "存入", "收入", "USD", "美元", "$", "港币",
        "港元", "HKD", "欧元", "EUR", "€", "日元", "日圆", "JPY", "英镑", "GBP", "外币"
    ]
    private static let wechatHeaders: Set<String> = ["微信支付", "微信支付凭证", "微信支付通知", "微信支付助手"]

    static func parse(_ input: PaymentSignal) -> PaymentParse {
        let parts = [input.title, input.subtitle, input.body]
        guard parts.allSatisfy({ $0.utf8.count <= 2_048 }),
              parts.reduce(0, { $0 + $1.utf8.count }) <= 2_048 else { return .ignored }
        let fields = parts.map {
            $0.folding(options: .widthInsensitive, locale: Locale(identifier: "zh_CN"))
                .uppercased().trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !fields[2].isEmpty else { return .ignored }
        let text = fields.joined(separator: "\n")
        guard !forbidden.contains(where: text.contains) else { return .ignored }
        if input.source == .wechat && !fields.prefix(2).contains(where: wechatHeaders.contains) {
            return .ignored
        }
        let hasRefund = text.contains("退款")
        guard !hasRefund || text.range(of: refund, options: .regularExpression) != nil else { return .ignored }
        guard hasRefund || text.range(of: debit, options: .regularExpression) != nil else { return .ignored }

        let hits = pattern.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard !hits.isEmpty else { return .missingAmount }
        guard hits.count == 1, let hit = hits.first,
              let verb = Range(hit.range(at: 1), in: text),
              let range = Range(hit.range(at: hit.range(at: 2).location == NSNotFound ? 3 : 2), in: text),
              let fen = Yuan.parse(String(text[range])), fen > 0,
              text[verb].contains("退款") == hasRefund else { return .ambiguous }
        return .candidate(.init(direction: hasRefund ? .refund : .debit, fen: fen,
                                isWeChat: input.source == .wechat || text.contains("微信支付") || text.contains("渠道微信")))
    }
}
