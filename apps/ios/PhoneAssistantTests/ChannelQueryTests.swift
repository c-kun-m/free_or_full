import XCTest
@testable import PhoneAssistant

@MainActor
final class ChannelQueryTests: XCTestCase {
    private let wechat = ChannelSelection.only(.wechat)
    private let now = Date(timeIntervalSince1970: 1_772_100_000)
    private var calendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        cal.firstWeekday = 2
        return cal
    }

    private func question(_ phrase: String) throws -> SpendingQuestion {
        guard case .spendingReport(let question) = LocalCommand.parse(phrase, now: now, calendar: calendar) else {
            XCTFail("Missing local answer for \(phrase)")
            throw BookError.invalid
        }
        return question
    }

    func testSupportedWholeQuestionsAndWakeReadOnlyPath() throws {
        let everyday = ["今天微信花了多少钱", "小管家，今天微信花了多少钱？", "帮我查一下今天微信支付的支出是多少。",
                        "我今天用微信付了多少钱", "微信今天花费了多少", "请问今天用微信一共花了多少钱",
                        "今日的微信支付消费是多少", "查看 今天 微信 支出明细", "今天微信支付了多少钱",
                        "今天微信支付了多少", "今天微信消费有几笔", "今天微信总支出是多少",
                        "今天我在微信上花了多少钱", "今天通过微信支付一共花了多少钱", "今天微信里共花了多少",
                        "今天使用微信支付的支出明细", "今天微信花了几块钱", "今天微信支付金额是多少",
                        "今天微信用了多少钱", "今天微信支付了多少笔", "今天微信总共几笔", "今天微信支付几笔",
                        "今天微信支出了几笔", "今天在微信上花了几笔钱", "今天微信消费记录", "今天微信花了多少元"]
        let daily = SpendingQuestion(period: .day, offset: 0, channel: wechat, detail: .category)
        for text in everyday {
            XCTAssertEqual(try question(text), daily, text)
            XCTAssertEqual(WakeWindow.query(text, enabled: true), .spendingReport(daily), text)
            XCTAssertNil(WakeWindow.query(text, enabled: false))
        }
        let others: [(String, SpendingQuestion)] = [
            ("本周微信交通花了多少", .init(period: .week, offset: 0, category: .transport, channel: wechat, detail: .category)),
            ("这个月微信支付的餐饮消费是多少", .init(period: .month, offset: 0, category: .food, channel: wechat, detail: .category)),
            ("上个星期餐饮的微信支出简报", .init(period: .week, offset: -1, category: .food, channel: wechat, detail: .brief)),
            ("本周微信和上周分别花了多少", .init(period: .week, offset: 0, channel: wechat, detail: .separate(-1))),
            ("今天比昨天微信多花了多少钱", .init(period: .day, offset: 0, channel: wechat, detail: .compare(-1))),
            ("今天微信比昨天多花了多少钱", .init(period: .day, offset: 0, channel: wechat, detail: .compare(-1))),
            ("今天微信和昨天微信合计花了多少钱", .init(period: .day, offset: 0, channel: wechat, detail: .together(-1))),
            ("本月和上月分别用微信花了多少", .init(period: .month, offset: 0, channel: wechat, detail: .separate(-1))),
            ("这周未标注渠道的支出明细", .init(period: .week, offset: 0, channel: .unmarked, detail: .category)),
            ("上月的银行卡直付总支出", .init(period: .month, offset: -1, channel: .only(.bankCard), detail: .category)),
            ("昨天现金花了多少", .init(period: .day, offset: -1, channel: .only(.cash), detail: .category)),
            ("前天支付宝的娱乐消费明细", .init(period: .day, offset: -2, category: .fun, channel: .only(.alipay), detail: .category)),
            ("本月其他渠道支出简报", .init(period: .month, offset: 0, channel: .only(.other), detail: .brief)),
            ("今天还有哪些消费没有确认", .init(period: .day, offset: 0, detail: .pending)),
            ("今天还有哪些微信扣款没核对", .init(period: .day, offset: 0, channel: wechat, detail: .pending)),
            ("上周微信有几笔待确认", .init(period: .week, offset: -1, channel: wechat, detail: .pending)),
            ("今天微信还有几条待核对的线索", .init(period: .day, offset: 0, channel: wechat, detail: .pending)),
            ("微信上周支出简报", .init(period: .week, offset: -1, channel: wechat, detail: .brief)),
            ("微信上个月消费总额", .init(period: .month, offset: -1, channel: wechat, detail: .category)),
            ("本月微信待核对的扣款", .init(period: .month, offset: 0, channel: wechat, detail: .pending))
        ]
        for (text, expected) in others {
            XCTAssertEqual(try question(text), expected, text)
            XCTAssertEqual(WakeWindow.query(text, enabled: true), .spendingReport(expected), text)
        }
        print("PA_CHANNEL routing=\(everyday.count + others.count)")
    }

    func testIncompleteRequestsStayLocalAndNeverTriggerAWrite() {
        let inputs = [
            "微信花了多少钱", "微信账单", "今天微信咖啡花了多少钱", "今天微信到家服务付款多少",
            "今天微信和支付宝共花了多少钱", "昨天支付宝比今天微信多花了多少钱", "今天微信和昨天现金分别花多少",
            "今天微信支付和刷卡哪个花费多", "这个月银行卡消费多少", "今天微信支付用银行卡扣了多少钱",
            "今天微信午饭和晚饭花了多少钱", "今天支付宝和银行卡账单", "今天支付宝比上月多花了多少钱",
            "今天微信支出减去退款后是多少", "昨天微信净额多少", "本月微信净支出", "上周微信退回 12 元",
            "今天微信退款20元，实际支出是多少", "今天退款多少钱", "本月微信帮别人代付了多少钱",
            "帮我分析上个月微信支出明细", "今天支付宝有哪些消费没有确认", "今天微信餐饮还有几笔没确认",
            "微信转账 50 元", "微信余额100元", "微信到账以后还有多少钱", "上周微信支付排名前十的商家",
            "今天微信和昨天和前天消费多少", "下周微信花了多少钱", "今天微信花了多少美元", "今天微信可报销支出多少",
            "今天微信餐饮和日用总消费", "今天微信我实际花了多少钱", "今天微信扣款金额",
            "微信上上周花了多少钱", "今天信用卡扣了多少", "上月云闪付消费总额", "我花呗的余额是多少",
            "今天微信超过100元的有几笔", "上月微信消费最多的三笔", "我微信付款的总金额是多少",
            "今天微信花了25元吗", "微信支付25元？", "今天微信午餐25元?", "微信支付了二十五块么",
            "今天微信花了多少" + String(repeating: "字", count: 520),
            String(repeating: "字", count: 522) + "昨天微信支付了多少"
        ]
        var wrong = [String]()
        for phrase in inputs {
            guard case .clarify(let text) = LocalCommand.parse(phrase), text.contains("未发送"),
                  WakeWindow.query(phrase, enabled: true) == nil else { wrong.append(phrase); continue }
        }
        XCTAssertEqual(wrong, [])
        XCTAssertNil(LocalCommand.parse("微信怎么换头像"))
        XCTAssertNil(LocalCommand.parse("微信能发多少个字"))
        XCTAssertNil(LocalCommand.parse("今天微信能发多少条消息"))
        XCTAssertNil(LocalCommand.parse("今天微信能发多少个字"))
        XCTAssertNil(LocalCommand.parse("今天微信可以加多少好友"))
        XCTAssertNil(LocalCommand.parse("今天微信可以发多少张图片"))
        XCTAssertNil(LocalCommand.parse("帮我介绍一下微信读书"))
        print("PA_CHANNEL clarification=\(inputs.count) incorrect=\(wrong.count)")
    }

    func testExplicitChannelInNewCommandIsSeparateFromTheTitle() async throws {
        guard case .expenses(let simple) = LocalCommand.parse("记账 微信 午饭25元，支付宝 地铁3元，现金 咖啡15元，支付宝会员9元") else {
            return XCTFail("Separated fields must not be confused with a merchant")
        }
        XCTAssertEqual(simple.map(\.title), ["午饭", "地铁", "咖啡", "支付宝会员"])
        XCTAssertEqual(simple.map(\.channel), [.wechat, .alipay, .cash, nil])
        let original = "记账，用微信支付午饭 25 元，支付宝付款地铁 3 元，现金支付咖啡 15 元，银行卡直付打车20元，微信读书会员9元"
        let command = try XCTUnwrap(LocalCommand.parse(original, now: now, calendar: calendar))
        guard case .expenses(let items) = command else { return XCTFail("Expected a review, no automatic save") }
        XCTAssertEqual(items.map(\.channel), [.wechat, .alipay, .cash, .bankCard, nil])
        XCTAssertEqual(items.map(\.title), ["午饭", "地铁", "咖啡", "打车", "微信读书会员"])
        XCTAssertEqual(items.map(\.fen), [2500, 300, 1500, 2000, 900])
        XCTAssertNil(WakeWindow.query(original, enabled: true))
        let book = DayBook(url: nil)
        let day = DayModel(book: book)
        await day.command(command, original: original, at: now)
        let empty = try await book.list(Expense.self)
        XCTAssertTrue(empty.isEmpty)
        let draft = try XCTUnwrap(day.sheet)
        try await day.save(draft.entries, from: draft)
        let report = try await book.spendingReport(question("今天微信花了多少钱"), at: now, calendar: calendar)
        XCTAssertEqual(report.rows.first?.totals.fen, 2500)
        XCTAssertEqual(report.rows.first?.coverage.unmarked, 1)
    }

    func testTwentyEightBeforeAndFortyAfterSingleConfirmation() async throws {
        let book = DayBook(url: nil)
        try await book.save([
            Expense(date: now, title: "午饭", fen: 2500, kind: .food, channel: .wechat),
            Expense(date: now, title: "地铁", fen: 300, kind: .transport, channel: .wechat),
            Expense(date: now, title: "微信消费", fen: 4000, kind: .food, source: "import")
        ])
        try await book.setPaymentSource(.wechat, enabled: true)
        let receipt = PaymentSignal(source: .wechat, title: "微信支付", body: "已扣款 12 元", deliveryID: UUID().uuidString)
        let accepted = try await book.receivePayment(receipt, now: now)
        XCTAssertEqual(accepted, .accepted)
        let q = try question("今天微信花了多少钱")
        let interval = BookPeriod.day.interval(at: now, calendar: calendar)
        let before = try await book.spendingReport(q, at: now, calendar: calendar)
        XCTAssertEqual(before.rows.first?.totals.fen, 2800)
        XCTAssertEqual(before.rows.first?.totals.count, 2)
        XCTAssertEqual(before.rows.first?.coverage.unmarked, 1)
        XCTAssertEqual(before.rows.first?.coverage.review.debits, 1)
        XCTAssertTrue(before.text.contains("28 元"))
        XCTAssertEqual(before.text, "今天已确认微信支出 2 笔，共 28 元。另有 1 条微信扣款待核对，1 笔支出未标注渠道。")
        XCTAssertFalse(before.text.contains("12 元"))
        XCTAssertFalse(before.text.contains("午饭"))
        let total = try await book.spending(interval)
        XCTAssertEqual(total.fen, 6800)
        let inbox = try await book.paymentInbox()
        let draft = try XCTUnwrap(inbox.items.first?.draft)
        try await book.save(draft.entries, accepting: draft.paymentReview)
        let replay = try await book.receivePayment(receipt, now: now)
        XCTAssertEqual(replay, .replay)
        let after = try await book.spendingReport(q, at: now, calendar: calendar)
        XCTAssertEqual(after.rows.first?.totals.fen, 4000)
        XCTAssertEqual(after.rows.first?.totals.count, 3)
        XCTAssertEqual(after.rows.first?.coverage.review.count, 0)
        let revised = try await book.spending(interval)
        XCTAssertEqual(revised.fen, 8000)
        XCTAssertEqual(before.rows.first?.totals.fen, 2800, "A previously spoken snapshot must remain immutable")
    }

    func testDuplicateAndRefundEvidenceIsSeparateFromConfirmedAndUnmarked() async throws {
        let book = DayBook(url: nil)
        try await book.save([Expense(date: now, title: "合成物品", fen: 10_000, kind: .food, channel: .wechat)])
        for source in PaymentSource.allCases { try await book.setPaymentSource(source, enabled: true) }
        for (source, text, shift) in [(PaymentSource.wechat, "已扣款 100 元", 0), (.wechat, "退款成功 20 元", 0),
                                      (.bank, "扣款成功 16 元", 0), (.wechat, "已扣款 21 元", -86400),
                                      (.wechat, "已扣款 15 元", 1)] {
            let signal = PaymentSignal(source: source, title: source == .wechat ? "微信支付" : "动账通知", body: text)
            let status = try await book.receivePayment(signal, now: now.addingTimeInterval(Double(shift)))
            XCTAssertEqual(status, .accepted)
        }
        let report = try await book.spendingReport(question("今天微信餐饮花了多少钱"), at: now, calendar: calendar)
        let row = try XCTUnwrap(report.rows.first)
        XCTAssertEqual(row.totals.fen, 10_000)
        XCTAssertEqual(row.coverage.review.debits, 1)
        XCTAssertEqual(row.coverage.review.duplicates, 1)
        XCTAssertEqual(row.coverage.review.refunds, 1)
        XCTAssertEqual(row.coverage.review.refundFen, 2000)
        XCTAssertEqual(row.coverage.unmarkedReview.debits, 1)
        XCTAssertTrue(report.text.contains("疑似重复"))
        XCTAssertTrue(report.text.contains("未分类"))
        XCTAssertTrue(report.text.contains("未抵扣"))
        XCTAssertFalse(report.text.contains("80 元"))
        let pending = try await book.spendingReport(question("今天还有哪些消费没有确认"), at: now, calendar: calendar)
        XCTAssertEqual(pending.rows.first?.coverage.review.count, 3)
        XCTAssertEqual(pending.rows.first?.totals.count, 0)
        XCTAssertFalse(pending.text.contains("元"))
        let inbox = try await book.paymentInbox()
        let scoped = inbox.within(.init(interval: row.interval, channel: wechat, through: now))
        XCTAssertEqual(scoped.items.count, 2)
        XCTAssertNil(scoped.batchDraft, "Hidden debits must never enter the batch")
        let noCash = try await book.spendingReport(question("今天现金支出多少"), at: now, calendar: calendar)
        XCTAssertTrue(noCash.text.contains("暂无已确认"))
        XCTAssertFalse(noCash.text.contains("0 元"))
    }
}
