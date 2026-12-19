import XCTest
@testable import PhoneAssistant

@MainActor
final class PaymentConfirmationTests: XCTestCase {
    func testCentAndTokenBoundaries() {
        let money: [(String, Int64)] = [("0.01", 1), ("0.3", 30), ("2", 200),
                                        ("701.06", 70106), ("1234.00", 123400),
                                        ("99999999.99", Yuan.maximum)]
        let bad = ["0", "0.00", ".1", "1.", "1.1.0", "1.005", "+1", "-5", "1e2", "1/2", "1×2",
                   "2_001", "1,,234", "1,\t,000", "1, 2", "1,2,31", "1;2", "1 2", "3千", "1万",
                   "1\u{200b}2", "1\u{2067}2", "1\u{202e}3", "1\u{00a0}5", "123456789", "100000000.00"]
        var valid = 0, invalid = 0, wrong = 0
        for channel in PaymentSource.allCases {
            func parse(_ text: String) -> PaymentMatch? {
                let signal = PaymentSignal(source: channel, title: channel == .wechat ? "微信支付" : "消费通知",
                                           body: text)
                guard case .candidate(let match) = PaymentFilter.parse(signal) else { return nil }
                return match
            }
            for verb in ["实付款", "已支付", "消费", "扣款成功", "退款到账"] {
                for (number, cents) in money {
                    for value in ["人民币 \(number) 元", "￥\(number)", "CNY \(number)", "\(number)元"] {
                        valid += 1
                        let want = PaymentMatch(direction: verb == "退款到账" ? .refund : .debit,
                                                fen: cents, isWeChat: channel == .wechat)
                        if parse("\(verb)：\(value)，账户余额 103 元") != want { wrong += 1 }
                    }
                }
                for value in bad {
                    for content in ["¥\(value)", "人民币 \(value) 元", "\(value)元"] {
                        invalid += 1
                        if parse("\(verb)：\(content)") != nil { wrong += 1 }
                    }
                }
            }
        }
        print("PA_PAYMENT boundaries=\(valid + invalid) positive=\(valid) wrong=\(wrong)")
        XCTAssertEqual(wrong, 0)
    }

    func testParseCostOnNormalAndBoundedInputs() {
        let inputs = [
            PaymentSignal(source: .wechat, title: "微信支付", body: "实付人民币 8.92 元，订单总额 9 元"),
            PaymentSignal(source: .bank, body: "您尾号 5013 卡扣款成功，交易金额 9.14 元"),
            PaymentSignal(source: .bank, body: String(repeating: "支付成功 人民币, ", count: 72)),
            PaymentSignal(source: .bank, body: "扣款" + String(repeating: " ", count: 2000) + "X"),
            PaymentSignal(source: .bank, body: "已支付 10 元" + String(repeating: "X", count: 2048))
        ]
        var timings = Array(repeating: [UInt64](), count: inputs.count)
        var matched = 0
        for i in 0..<100 {
            for j in inputs.indices {
                let start = DispatchTime.now().uptimeNanoseconds
                let result = PaymentFilter.parse(inputs[j])
                if i > 0 { timings[j].append(DispatchTime.now().uptimeNanoseconds - start) }
                if case .candidate = result { matched += 1 }
            }
        }
        XCTAssertEqual(matched, 200)
        let p95 = timings.map { $0.sorted()[94] }
        print("PA_PAYMENT parser_p95_ns_each_99=\(p95)")
        // Detect the repeated-space regression with headroom for slow CI.
        XCTAssertLessThan(p95[3], max(100_000_000, p95[2] * 20))
    }

    // Frozen after the first 95 examples, before running this second group.
    // These samples are fictional. They say nothing about push delivery rates.
    func testIndependentPhrases() {
        var cases: [(PaymentSignal, PaymentMatch?)] = []
        let valid: [(PaymentSource, String, String, Int64, Bool, PaymentDirection)] = [
            (.wechat, "微信支付凭证", "缴费成功通知\n已成功支付：人民币15.40元", 1540, true, .debit),
            (.wechat, "微信支付通知", "付款成功\n付款金额为人民币0.05元\n有效期一天", 5, true, .debit),
            (.wechat, "微信支付", "扣款成功\n交易详情\n交易金额：￥9.80", 980, true, .debit),
            (.wechat, "微信支付助手", "退款成功\n退款金额 31 元\n原订单金额 49 元", 3100, true, .refund),
            (.wechat, "微信支付", "部分退款已到账，退款金额：¥3.22", 322, true, .refund),
            (.wechat, "微信支付", "支付成功，交易金额：人民币 9,876.54 元", 987654, true, .debit),
            (.wechat, "微信支付", "实际付款 ６６．６ 元\n余额为 1000 元", 6660, true, .debit),
            (.wechat, "微信支付", "付款成功，支付金额¥5.01，支付时间07:30", 501, true, .debit),
            (.wechat, "微信支付", "实付金额：0.09 元，该笔订单已完成", 9, true, .debit),
            (.wechat, "微信支付", "实付 73 元，支付方式：零钱", 7300, true, .debit),
            (.bank, "借记卡通知", "您尾号0831卡在微信支付消费 16.30 元，余额 2,301.50 元。", 1630, true, .debit),
            (.bank, "资金变动", "交易渠道微信\n消费支出人民币8.15元\n商户 翠竹园", 815, true, .debit),
            (.bank, "动账通知", "支出：￥155，账户可用 408.30 元", 15500, false, .debit),
            (.bank, "卡交易", "微信支付，支出金额为人民币 12,005.00 元。", 1200500, true, .debit),
            (.bank, "动账通知", "人民币账户已扣款 19.06 元。", 1906, false, .debit),
            (.bank, "优惠商户", "消费 128.93 元，商户 CADENCE 商店", 12893, false, .debit),
            (.bank, "信用卡动账", "尾号 0057 的卡消费人民币 19 元，如需帮助请咨询客服。", 1900, false, .debit),
            (.bank, "支付成功", "交易金额：CNY 67.65，商户：螺丝店", 6765, false, .debit),
            (.bank, "退款成功", "退款金额：18.02 元，原订单尾号 9245", 1802, false, .refund),
            (.bank, "通知", "已付款：人民币 \u{00a0}1,000 元，渠道：微信支付", 100000, true, .debit),
        ]
        for (source, title, body, fen, wechat, direction) in valid {
            cases.append((PaymentSignal(source: source, title: title, body: body),
                          .init(direction: direction, fen: fen, isWeChat: wechat)))
        }
        let excluded = [
            "扣款还未完成，交易金额 65 元", "还没支付成功 24 元", "支付不成功，金额 55.40 元",
            "将要扣款 85 元", "计划扣款 15 元", "扣款 23元未执行", "转账支出 78 元",
            "正在扣款 10 元", "正在申请扣款 31.50 元", "建议消费 9.99 元", "本次无需支付，实付 0 元",
            "消费 1 元可得 2 积分", "本日消费 124 元，共 6 笔", "上月支出 81 元", "今日共支出 44 元",
            "交易总额 188 元，退款中", "优惠后应实付 89 元", "需付款 250 元", "微信支付，免扣款 1 元",
            "支付成功，活动券面额 30 元，余额 70 元", "候补未支付，消费 8 元", "退款成功，可用额度 80 元",
            "交易成功，只有余额 12 元", "退款成功，退款金额 12 元，退款金额 13 元",
            "支付成功，付款金额：￥15.00，退款中", "扣款成功 10 元，退款到账 10 元", "退款成功，原消费人民币15元",
            "消费人民币1,23,456元", "消费人民币1,,234元", "消费￥5千元", "实付¥9×3", "扣款¥12:00",
            "扣款¥8.91到9.91", "实付¥10—15", "消费 ¥3,  004元", "支付成功，付款金额 13.567元",
            "消费 100 元，币种为新台币", "消费 9 元，币种 CAD", "消费 30元，币种 THB",
            "消费 7 元，卡币种为 CHF", "消费 12 元，币种为澳大利亚元", "消费 9.80 元，币种 NZD",
            "退款到账 ¥1.1.0", "支出人民币 4,900.01 元以上", "交易密码 882344，支付成功 6 元",
            "付款成功，支付金额：人民币 3,780 元，含验证码", "消费 ¥2.00\u{200b}0", "消费 ¥7\u{202e}90",
            "支付成功，找不到付款金额，只有可用余额 69.00 元", "微信支付，已退款 0 元"
        ]
        for body in excluded { cases.append((.init(source: .bank, body: body), nil)) }
        var missed: [Int] = [], wrong: [Int] = [], falseMatches: [Int] = []
        for (i, pair) in cases.enumerated() {
            switch PaymentFilter.parse(pair.0) {
            case .candidate(let match):
                if let expected = pair.1 {
                    if match != expected { wrong.append(i + 1) }
                } else { falseMatches.append(i + 1) }
            default:
                if pair.1 != nil { missed.append(i + 1) }
            }
        }
        print("PA_PAYMENT confirmation=\(cases.count) positive=\(valid.count) missed=\(missed.count) wrong=\(wrong.count) false=\(falseMatches.count)")
        XCTAssertTrue(missed.isEmpty, "Missed \(missed)")
        XCTAssertTrue(wrong.isEmpty, "Wrong \(wrong)")
        XCTAssertTrue(falseMatches.isEmpty, "False \(falseMatches)")
    }
}
