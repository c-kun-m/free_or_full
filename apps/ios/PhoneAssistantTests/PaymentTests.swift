import XCTest
@testable import PhoneAssistant

@MainActor
final class PaymentTests: XCTestCase {
    private let paid = PaymentSignal(source: .wechat, title: "微信支付", body: "实付 25.00 元")
    private let bank = PaymentSignal(source: .bank, body: "消费人民币 12.50 元，交易渠道微信，余额 306.00 元")
    private let refund = PaymentSignal(source: .wechat, title: "微信支付", body: "退款成功 5.00 元")

    func testSyntheticN01ThroughN12() {
        let debit = PaymentParse.candidate(.init(direction: .debit, fen: 2500, isWeChat: true))
        let cases: [(String, PaymentSignal, PaymentParse)] = [
            ("N01", paid, debit),
            ("N02", bank, .candidate(.init(direction: .debit, fen: 1250, isWeChat: true))),
            ("N03", .init(source: .wechat, title: "微信支付", body: "付款成功"), .missingAmount),
            ("N04", .init(source: .wechat, body: "你收到了一条新消息"), .ignored),
            ("N05", .init(source: .wechat, title: "同学", body: "今晚 AA 每人 25 元，记得带伞"), .ignored),
            ("N06", .init(source: .wechat, title: "微信支付", body: "本周支付满 50 元减 10 元"), .ignored),
            ("N07", .init(source: .wechat, title: "微信支付", body: "待付款 28 元，剩余 10 分钟"), .ignored),
            ("N08", .init(source: .wechat, title: "微信支付", body: "支付失败，未扣款 28 元"), .ignored),
            ("N09", refund, .candidate(.init(direction: .refund, fen: 500, isWeChat: true))),
            ("N10", .init(source: .wechat, title: "微信支付", body: "收款到账 25 元"), .ignored),
            ("N11", .init(source: .wechat, title: "微信支付", body: "验证码用于支付，请勿泄露"), .ignored),
            ("N12", paid, debit) // A contact can imitate both fields, hence review only.
        ]
        for (id, input, expected) in cases {
            XCTAssertEqual(PaymentFilter.parse(input), expected, id)
        }
    }

    func testMoneyMustBeBoundToAnUnambiguousVerb() {
        for body in ["消费人民币１.０１元", "扣款 ￥1.01", "支出：1.01元", "已支付 CNY 1.01，余额 555.03元",
                     "订单总额 4 元，实付金额 1.01 元", "成功扣款人民币1.01元"] {
            XCTAssertEqual(PaymentFilter.parse(.init(source: .bank, body: body)),
                           .candidate(.init(direction: .debit, fen: 101, isWeChat: false)), body)
        }
        for body in ["支付成功，余额 500元", "实付 ￥1.234", "消费¥1,234.50", "消费¥1.2.3", "实付￥123456789",
                     "实付 20 美元", "消费 0 元", "实付 -5 元", "消费 2 元，扣款 3 元", "退款成功，原消费 33 元",
                     "验证码 123456 使用后扣款 50 元", "扣款 1 元 http://invalid.example", "预计扣款 99元",
                     "预授权消费 19 元", "支付成功 5 元，退款申请 1 元", "实付 4 万元", "实付 ¥4万",
                     "支付成功 5 元" + String(repeating: "x", count: 2048)] {
            if case .candidate = PaymentFilter.parse(.init(source: .bank, body: body)) {
                XCTFail("Unexpected payment match for synthetic input \(body.prefix(40))")
            }
        }
        XCTAssertEqual(PaymentFilter.parse(.init(source: .wechat, title: "同学", body: paid.body)), .ignored)
        XCTAssertEqual(PaymentFilter.parse(.init(source: .wechat, subtitle: "微信支付", body: paid.body)),
                       PaymentFilter.parse(paid))
    }

    func testIntentOptInProtectedStorageAndReopen() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let book = DayBook(url: folder.appending(path: "inbox.sqlite"))
        let intent = ReceivePaymentIntent()
        intent.source = .wechat
        intent.notificationTitle = "微信支付"
        intent.body = "实付 25 元，商户：SYNTHETIC_PRIVATE_BODY"
        intent.deliveryID = UUID().uuidString
        let off = await intent.receive(book: book, available: true)
        XCTAssertEqual(off, .disabled)
        try await book.setPaymentSource(.wechat, enabled: true)
        let locked = await intent.receive(book: book, available: false)
        XCTAssertEqual(locked, .unavailable)
        let ok = await intent.receive(book: book, available: true)
        XCTAssertEqual(ok, .accepted)
        let other = try await book.receivePayment(bank)
        XCTAssertEqual(other, .disabled)
        intent.body = "动态码 SYNTHETIC_CODE，支付成功 7 元"
        let filtered = await intent.receive(book: book, available: true)
        XCTAssertEqual(filtered, .ignored)
        await book.close()
        for url in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            let bytes = try Data(contentsOf: url)
            XCTAssertNil(bytes.range(of: Data("SYNTHETIC_".utf8)))
            XCTAssertNil(bytes.range(of: Data(try XCTUnwrap(intent.deliveryID).utf8)))
        }
        let snapshot = try await book.paymentInbox()
        XCTAssertEqual(snapshot.items.count, 1)
        XCTAssertEqual(snapshot.stats[.wechat], PaymentStats(enabled: true, received: 2, accepted: 1))
        XCTAssertNil(snapshot.stats[.bank])
        try await book.setPaymentSource(.wechat, enabled: false)
        let count = try await book.paymentCount()
        XCTAssertEqual(count, 1)
        try await book.clearPayments()
        let wiped = try await book.paymentInbox()
        XCTAssertTrue(wiped.items.isEmpty && wiped.stats.isEmpty)
        await book.close()
    }

    func testReplaysAreScopedAndSameAmountIsOnlyAHint() async throws {
        let book = DayBook(url: nil)
        try await book.setPaymentSource(.wechat, enabled: true)
        try await book.setPaymentSource(.bank, enabled: true)
        var event = paid
        event.deliveryID = UUID().uuidString
        let signal = event
        let results = try await withThrowingTaskGroup(of: PaymentReceipt.self) { group in
            for _ in 1...20 { group.addTask { try await book.receivePayment(signal) } }
            var values: [PaymentReceipt] = []
            for try await result in group { values.append(result) }
            return values
        }
        XCTAssertEqual(results.filter { $0 == .accepted }.count, 1)
        XCTAssertEqual(results.filter { $0 == .replay }.count, 19)
        let cross = PaymentSignal(source: .bank, body: "微信支付消费人民币25.00元", deliveryID: signal.deliveryID)
        for item in [paid, paid, cross] {
            let received = try await book.receivePayment(item)
            XCTAssertEqual(received, .accepted)
        }
        let snapshot = try await book.paymentInbox()
        XCTAssertEqual(snapshot.items.count, 4)
        XCTAssertTrue(snapshot.items.allSatisfy(\.possibleDuplicate))
        let deposits = try await book.list(Expense.self)
        XCTAssertTrue(deposits.isEmpty)
        for item in snapshot.items { try await book.dismissPayment(item.id) }
        let replay = try await book.receivePayment(event)
        XCTAssertEqual(replay, .replay)
        let count = try await book.paymentCount()
        XCTAssertEqual(count, 0)
    }

    func testExplicitReviewMakesOnlyOneEditableLedgerAndSyncEntry() async throws {
        let book = DayBook(url: nil)
        try await book.enableMirror(binding: "synthetic-device")
        try await book.setPaymentSource(.wechat, enabled: true)
        var event = paid
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        event.notifiedAt = now.addingTimeInterval(-30)
        event.deliveryID = UUID().uuidString
        _ = try await book.receivePayment(event, now: now)
        _ = try await book.receivePayment(refund, now: now)
        let before = try await book.mirrorStatus()
        XCTAssertEqual(before.pending, 0)
        let snapshot = try await book.paymentInbox()
        let expense = try XCTUnwrap(snapshot.items.first { $0.match.direction == .debit })
        XCTAssertEqual(expense.date, event.notifiedAt)
        XCTAssertTrue(expense.hasNotificationDate)
        let draft = try XCTUnwrap(expense.draft)
        var edited = try XCTUnwrap(draft.entries.first)
        edited.title = "早餐"
        edited.fen = 1234
        edited.kind = .food
        let day = DayModel(book: book)
        try await day.save([edited], from: draft)
        do {
            try await day.save([edited], from: draft)
            XCTFail("stale editor")
        } catch { XCTAssertEqual(error as? BookError, .changed) }
        let retry = try await book.receivePayment(event, now: now)
        XCTAssertEqual(retry, .replay)
        let after = try await book.mirrorStatus()
        XCTAssertEqual(after.pending, 1)
        let file = try await book.archive()
        let archive = try BookArchive.open(file.bytes, key: file.key)
        XCTAssertEqual(archive.count, 1)
        XCTAssertEqual(archive.expenses.first?.title, "早餐")
        XCTAssertEqual(archive.expenses.first?.source, "import")
        let dayTotal = try await book.spending(BookPeriod.day.interval(at: now))
        XCTAssertEqual(dayTotal.fen, 1234)
        let pending = try await book.paymentInbox()
        XCTAssertEqual(pending.items.count, 1)
        XCTAssertNil(pending.items.first?.draft)
        let credit = try XCTUnwrap(pending.items.first)
        edited.id = credit.id
        do {
            try await book.save([edited], accepting: credit.id)
            XCTFail("refund became a debit")
        } catch { XCTAssertEqual(error as? BookError, .changed) }
        let remaining = try await book.paymentCount()
        XCTAssertEqual(remaining, 1)
    }

    func testFailureAfterClaimRollsBackAndKeepsCandidate() async throws {
        let book = DayBook(url: nil)
        try await book.setPaymentSource(.wechat, enabled: true)
        _ = try await book.receivePayment(paid)
        let snapshot = try await book.paymentInbox()
        let draft = try XCTUnwrap(snapshot.items.first?.draft)
        let item = try XCTUnwrap(draft.entries.first)
        // Simulate a colliding tombstone after the candidate has been claimed.
        let saved = try await book.save([item])
        let duplicate = try await book.paymentInbox()
        XCTAssertTrue(duplicate.items[0].possibleDuplicate)
        try await book.remove(saved[0])
        do {
            try await book.save([item], accepting: item.id)
            XCTFail("should roll back")
        } catch { XCTAssertEqual(error as? BookError, .changed) }
        let count = try await book.paymentCount()
        let expenses = try await book.list(Expense.self)
        XCTAssertEqual(count, 1)
        XCTAssertTrue(expenses.isEmpty)
    }

    func testCapacityAndDateFallbackAreExplicit() async throws {
        let book = DayBook(url: nil)
        try await book.setPaymentSource(.wechat, enabled: true)
        var input = paid
        let now = Date()
        input.notifiedAt = now.addingTimeInterval(900)
        var times = [Double]()
        for i in 0..<DayBook.paymentLimit {
            let start = ContinuousClock.now
            let receipt = try await book.receivePayment(input, now: now.addingTimeInterval(Double(i)))
            let duration = start.duration(to: .now).components
            times.append(Double(duration.seconds) * 1_000 + Double(duration.attoseconds) / 1e15)
            XCTAssertEqual(receipt, .accepted)
        }
        let extra = try await book.receivePayment(paid)
        XCTAssertEqual(extra, .full)
        let snapshot = try await book.paymentInbox()
        XCTAssertEqual(snapshot.items.count, DayBook.paymentLimit)
        XCTAssertTrue(snapshot.items.allSatisfy { !$0.hasNotificationDate })
        print("PAYMENT_IN_MEMORY_MS n=\(times.count) p50=\(times.sorted()[149]) p95=\(times.sorted()[284])")
    }
}
