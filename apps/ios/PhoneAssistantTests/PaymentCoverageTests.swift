import XCTest
@testable import PhoneAssistant

@MainActor
final class PaymentCoverageTests: XCTestCase {
    // Fictitious notifications only. Cover split fields, incomplete state,
    // malformed numbers and messages that reuse payment words in promotions.
    private struct Fixture {
        let channel: PaymentSource
        let body: String
        let expected: Int64?
        var title: String = ""
        var subtitle: String = ""
        var refund = false
        var wechat = false
        init(_ channel: PaymentSource, _ body: String, _ expected: Int64? = nil,
             title: String? = nil, subtitle: String = "", refund: Bool = false, wechat: Bool = false) {
            self.channel = channel
            self.body = body
            self.expected = expected
            self.title = title ?? (channel == .wechat ? "微信支付" : "动账提醒")
            self.subtitle = subtitle
            self.refund = refund
            self.wechat = channel == .wechat || wechat
        }
        var signal: PaymentSignal {
            .init(source: channel, title: title, subtitle: subtitle, body: body)
        }
    }

    private func fixtures() -> [Fixture] {
        var items = [
            Fixture(.wechat, "订单金额 30 元，实付 23.50 元", 2350),
            Fixture(.wechat, "微信支付成功，支付金额：￥１２．５０", 1250),
            Fixture(.wechat, "支付金额：人民币 65.09 元", 6509, title: "微信支付凭证", subtitle: "付款成功"),
            Fixture(.wechat, "已支付人民币 0.01 元", 1, title: "服务通知", subtitle: "微信支付助手"),
            Fixture(.wechat, "付款成功\n商户：松鼠书房\n付款金额：¥32.06", 3206),
            Fixture(.wechat, "实际支付 18.00 元，商家优惠 2 元", 1800),
            Fixture(.wechat, "扣款成功：人民币 1,234.50 元", 123450),
            Fixture(.wechat, "支付成功，支付金额为 CNY 18.70，当前余额 9.91 元", 1870),
            Fixture(.wechat, "退款到账：人民币¥5.00元", 500, refund: true),
            Fixture(.wechat, "退款成功，退款金额：人民币 2.01 元", 201, refund: true),
            Fixture(.bank, "您尾号 0421 的卡消费人民币 125 元，余额 850元", 12500),
            Fixture(.bank, "快捷支付消费成功 7.01 元", 701),
            Fixture(.bank, "支出金额：人民币 20.00 元，渠道微信支付", 2000, wechat: true),
            Fixture(.bank, "微信支付，扣款金额为人民币 38.32 元，余额 560.04 元", 3832, wechat: true),
            Fixture(.bank, "微信支付，成功扣款人民币 3,200.07 元", 320007, wechat: true),
            Fixture(.bank, "支付成功，交易金额：人民币 60 元", 6000),
            Fixture(.bank, "支付成功。支付金额：¥8.02。可用余额：¥90.01。", 802),
            Fixture(.bank, "交易渠道微信，已付款 43 元", 4300, wechat: true),
            Fixture(.bank, "消费 99.99 元，商户：橘子书店", 9999),
            Fixture(.bank, "消费人民币 12,345,678.90 元", 1234567890),
            Fixture(.bank, "已退款 7.01元", 701, refund: true),
            Fixture(.bank, "退款已到账，退款金额：¥8.90", 890, refund: true),
            Fixture(.wechat, "支付成功，支付金额¥12", title: "好友"),
            Fixture(.wechat, "实付 26 元", title: "微信支付提醒群"),
            Fixture(.wechat, "某人发来一条消息", title: ""),
            Fixture(.wechat, "付款成功，余额 290 元"),
            Fixture(.wechat, "退款成功。原金额 50 元"),
            Fixture(.wechat, "商家提示：待付款，支付金额¥8"),
            Fixture(.wechat, "支付成功。订单金额 99.00 元。"),
            Fixture(.wechat, "支付成功，扣款金额 12元，实付 11元"),
            Fixture(.wechat, "完成任务后实付 8 元即可参与抽奖"),
            Fixture(.wechat, "实付 2.33 元，申请退款 0.50 元"),
            Fixture(.wechat, "已支付 25 元，成功退款 5 元"),
            Fixture(.wechat, "付款成功，支付金额 25 元，退款金额 8 元"),
            Fixture(.wechat, "支付成功，付款金额 28 元，支付金额 29 元"),
            Fixture(.wechat, "付款成功，交易金额 ￥25.00，付款金额 ￥27"),
            Fixture(.wechat, "付款成功，支付金额 3 元，验证码为 867432"),
            Fixture(.wechat, "你收到一条微信支付通知"),
            Fixture(.wechat, ""),
        ]
        for text in [
            "您的本次交易金额：12.90元", "支付金额：20.00元", "退款金额：6元", "交易金额 28 元，余额 300 元",
            "金额 99 元", "消费预授权 18元", "不会扣款 12.50 元", "未能扣款 28 元", "并未扣款 20元",
            "可能扣款 7 元", "将自动扣款 22 元", "需扣款 20 元", "已拒绝扣款 23 元", "尝试扣款 99 元",
            "请确认扣款 12 元", "请核实是否消费 25 元", "如需消费 20 元，请先确认", "扣款 99 元未完成",
            "昨日累计支出 68 元", "本月支出 3,000 元", "本周支出 125 元", "本年度总消费 9 元",
            "下笔消费 10 元送 1 元", "消费 20元可获积分", "每消费 10 元积 1 分", "单笔消费 30 元即可获礼",
            "消费 20 元享优惠", "消费 10 元赠好礼", "消费 5 元/次", "消费 ¥10 + 3 元",
            "消费 ¥2, 000.00", "已支付 ¥2_000", "扣款¥3-9", "实付¥1.20.5元", "支付成功￥2.555",
            "消费人民币 3,00.00 元", "消费人民币 2,001,15 元", "消费人民币 1,234.500 元", "扣款人民币 000,999 元",
            "消费人民币 123,456,789.00 元", "消费¥1,234.50", "消费人民币 9 元 5 角", "支出 7 元八角",
            "支付成功，支付金额：$15", "支出 5 美元", "消费 50 元，币种 AUD", "扣款 30元，币种为加元",
            "支付成功，交易金额：余额 ¥850", "支付成功 支付金额 ¥1e3", "退款成功，消费 20 元",
            "信用卡还款 240 元", "验证码 1245，扣款 42 元", "请点击链接，扣款金额 25 元",
            "支付成功 50 元，未成功退款 9 元", "您的原消费 100 元已撤销", "冻结扣款 9 元",
        ] { items.append(Fixture(.bank, text)) }
        return items
    }

    func testPaymentNotices() {
        let all = fixtures()
        let positives = all.filter { $0.expected != nil }.count
        var wrong: [Int] = [], missed: [Int] = [], falseMatches: [Int] = []
        for (i, f) in all.enumerated() {
            if case .candidate(let m) = PaymentFilter.parse(f.signal) {
                guard let value = f.expected else { falseMatches.append(i + 1); continue }
                if m.fen != value || m.direction != (f.refund ? .refund : .debit) || m.isWeChat != f.wechat {
                    wrong.append(i + 1)
                }
            } else if f.expected != nil {
                missed.append(i + 1)
            }
        }
        print("PA_PAYMENT total=\(all.count) positive=\(positives) missed=\(missed.count) wrong=\(wrong.count) false=\(falseMatches.count)")
        XCTAssertTrue(missed.isEmpty, "Missed fixtures \(missed)")
        XCTAssertTrue(wrong.isEmpty, "Incorrect candidates \(wrong)")
        XCTAssertTrue(falseMatches.isEmpty, "False candidates \(falseMatches)")
    }

    func testCheckModeCannotConsumeARealDeliveryOrChangeCounters() async throws {
        let book = DayBook(url: nil)
        let action = ReceivePaymentIntent()
        action.source = .wechat
        action.notificationTitle = "微信支付"
        action.body = "支付成功，交易金额：人民币 85.73 元，商户 SYNTHETIC_SECRET"
        action.deliveryID = UUID().uuidString
        XCTAssertFalse(action.checkOnly)
        action.checkOnly = true
        let disabled = await action.receive(book: book, available: true)
        XCTAssertEqual(disabled, .disabled)
        try await book.setPaymentSource(.wechat, enabled: true)
        let locked = await action.receive(book: book, available: false)
        XCTAssertEqual(locked, .unavailable)
        let result = await action.receive(book: book, available: true)
        XCTAssertEqual(result, .previewDebit)
        XCTAssertFalse(result.rawValue.contains("85") || result.rawValue.contains("SYNTHETIC"))
        let preview = try await book.paymentInbox()
        XCTAssertEqual(preview.stats[.wechat], PaymentStats(enabled: true))
        XCTAssertTrue(preview.items.isEmpty)
        action.checkOnly = false
        let accepted = await action.receive(book: book, available: true)
        XCTAssertEqual(accepted, .accepted)
        action.checkOnly = true
        let repeated = await action.receive(book: book, available: true)
        XCTAssertEqual(repeated, .previewDebit)
        action.body = "退款已到账 9 元"
        let refund = await action.receive(book: book, available: true)
        XCTAssertEqual(refund, .previewRefund)
        let after = try await book.paymentInbox()
        XCTAssertEqual(after.stats[.wechat], PaymentStats(enabled: true, received: 1, accepted: 1))
        XCTAssertEqual(after.items.map(\.match.fen), [8573])
        let entries = try await book.list(Expense.self)
        XCTAssertTrue(entries.isEmpty)
    }

    func testMissingFieldDiagnosticsAreLocalAndAdditive() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let book = DayBook(url: folder.appending(path: "payment.sqlite"))
        try await book.setPaymentSource(.wechat, enabled: true)
        let samples: [(String, String, PaymentReceipt)] = [
            ("微信支付", "  \n ", .noBody),
            ("SYNTHETIC_HIDDEN_TITLE", "实付 13 元", .headerMismatch),
            ("", "SYNTHETIC_HIDDEN_BODY", .headerMismatch),
            ("微信支付", "付款成功", .missingAmount),
            ("微信支付", "实付 5 元，扣款 4 元", .ambiguous),
            ("微信支付", "验证码 4837", .ignored)
        ]
        for (title, body, expected) in samples {
            let input = PaymentSignal(source: .wechat, title: title, body: body)
            let trial = try await book.receivePayment(input, checkOnly: true)
            let receipt = try await book.receivePayment(input)
            XCTAssertEqual(trial, expected)
            XCTAssertEqual(receipt, expected)
        }
        await book.close()
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            let data = try Data(contentsOf: file)
            XCTAssertNil(data.range(of: Data("SYNTHETIC_HIDDEN".utf8)))
        }
        let inbox = try await book.paymentInbox()
        XCTAssertTrue(inbox.items.isEmpty)
        XCTAssertEqual(inbox.stats[.wechat], PaymentStats(enabled: true, received: 6, missing: 1,
                                                         ambiguous: 1, noBody: 1, headerMismatch: 2))
        XCTAssertEqual(inbox.stats[.wechat]?.ignored, 1)
        try await book.clearPayments()
        try await book.setPaymentSource(.wechat, enabled: true)
        let empty = try await book.paymentInbox()
        XCTAssertEqual(empty.stats[.wechat], PaymentStats(enabled: true))
        await book.close()
    }
}
