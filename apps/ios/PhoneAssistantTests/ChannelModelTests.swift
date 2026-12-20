import XCTest
@testable import PhoneAssistant

@MainActor
final class ChannelModelTests: XCTestCase {
    private let scope = SpendingFilter(channel: .only(.wechat), category: .food)
    private let query = SpendingQuestion(period: .day, offset: 0, channel: .only(.wechat), detail: .category)

    func testChangingFilterImmediatelyDropsTheOldAmountAndKeepsBothConstraints() async throws {
        let book = DayBook(url: nil)
        let now = Date()
        let yesterday = BookPeriod.day.interval(at: now, offset: -1).start
        let day = DayModel(book: book)
        try await book.save([
            Expense(date: now, title: "午饭", fen: 2500, kind: .food, channel: .wechat),
            Expense(date: now, title: "地铁", fen: 300, kind: .transport, channel: .wechat),
            Expense(date: now, title: "晚饭", fen: 1200, kind: .food, channel: .alipay),
            Expense(date: now, title: "旧记录", fen: 4000, kind: .food),
            Expense(date: yesterday, title: "早饭", fen: 500, kind: .food, channel: .wechat)
        ])
        await day.refresh(at: now)
        XCTAssertEqual(day.spending.fen, 8000)
        XCTAssertEqual(day.coverage.unmarked, 1)
        day.apply(scope)
        XCTAssertTrue(day.expenses.isEmpty)
        XCTAssertEqual(day.spending.count, 0)
        await day.refresh(at: now)
        XCTAssertEqual(day.spending.fen, 2500)
        XCTAssertEqual(day.expenses.map(\.title), ["午饭"])
        XCTAssertEqual(day.coverage.unmarked, 1)
        day.choose(.day, offset: -1)
        await day.refresh(at: now)
        XCTAssertEqual(day.spending.fen, 500)
        XCTAssertEqual(day.filter, scope)
        XCTAssertEqual(day.coverage.unmarked, 0)
        day.choose(.day, filter: scope.unmarked)
        await day.refresh(at: now)
        XCTAssertEqual(day.expenses.map(\.title), ["旧记录"])
        XCTAssertEqual(day.coverage.unmarked, 0)
        day.apply(SpendingFilter())
        await day.refresh(at: now)
        XCTAssertEqual(day.spending.fen, 8000)
    }

    func testDeliveryReviewEditAndDeleteRefreshTheOriginalAnswerWithoutSpeakingAgain() async throws {
        let book = DayBook(url: nil)
        let day = DayModel(book: book)
        let now = Date()
        try await book.setPaymentSource(.wechat, enabled: true)
        try await book.save([Expense(date: now, title: "午饭", fen: 2500, channel: .wechat)])
        await day.command(.spendingReport(query), original: "今天微信花了多少钱", at: now)
        let first = try XCTUnwrap(day.reply)
        XCTAssertTrue(first.allowAutomaticRead)
        await day.refreshReport(at: now)
        XCTAssertEqual(day.reply?.id, first.id, "An unchanged snapshot must not start another narration")
        let receipt = PaymentSignal(source: .wechat, title: "微信支付", body: "已扣款 3 元")
        _ = try await book.receivePayment(receipt, now: now)
        await day.refreshReport(at: now)
        XCTAssertEqual(day.reply?.report?.rows.first?.coverage.review.debits, 1)
        XCTAssertEqual(day.reply?.allowAutomaticRead, false)
        let inbox = try await book.paymentInbox()
        let draft = try XCTUnwrap(inbox.items.first?.draft)
        try await day.save(draft.entries, from: draft)
        XCTAssertEqual(day.reply?.report?.rows.first?.totals.fen, 2800)
        XCTAssertEqual(day.reply?.report?.rows.first?.coverage.review.count, 0)
        XCTAssertEqual(day.reply?.allowAutomaticRead, false)
        let saved = try XCTUnwrap(day.expenses.first { $0.fen == 300 })
        var change = saved
        change.channel = .cash
        try await day.save([change], from: ExpenseDraft(entries: [saved]))
        XCTAssertEqual(day.reply?.report?.rows.first?.totals.fen, 2500)
        XCTAssertEqual(day.spending.fen, 2800)
        await day.remove(try XCTUnwrap(day.expenses.first { $0.fen == 2500 }))
        XCTAssertTrue(day.reply?.text.contains("暂无已确认") == true)
        XCTAssertEqual(day.reply?.allowAutomaticRead, false)
        XCTAssertEqual(day.spending.fen, 300)
        XCTAssertEqual(first.report?.rows.first?.totals.fen, 2500)
    }

    func testDateChangeDismissAndNewCommandDoNotResurrectAnEarlierQuery() async throws {
        let day = DayModel(book: DayBook(url: nil))
        let now = Date()
        await day.command(.spendingReport(query), original: "今天微信花了多少钱", at: now)
        await day.refreshReport(at: BookPeriod.day.interval(at: now).end)
        XCTAssertNil(day.reply?.report)
        XCTAssertTrue(day.reply?.text.contains("日期范围已改变") == true)
        await day.command(.spendingReport(query), original: "今天微信花了多少钱", at: now)
        day.show(nil)
        await day.refresh(at: now)
        XCTAssertNil(day.reply)
        await day.command(.clarify("新的问题"), original: "合成问题", at: now)
        await day.refreshReport(at: now)
        XCTAssertEqual(day.reply?.text, "新的问题")
    }

    func testScopedBatchNeverConsumesAHiddenDebitOrRefundAndRechecksRiskOutsideWindow() async throws {
        let book = DayBook(url: nil)
        let now = Date()
        let interval = BookPeriod.day.interval(at: now)
        let previous = interval.start.addingTimeInterval(-1)
        let day = DayModel(book: book)
        for source in PaymentSource.allCases { try await book.setPaymentSource(source, enabled: true) }
        for (source, message, time) in [(PaymentSource.wechat, "已扣款 12 元", now),
                                        (.wechat, "已扣款 24 元", now), (.wechat, "已扣款 25 元", previous),
                                        (.bank, "扣款 7 元", now), (.wechat, "退款成功 5 元", now)] {
            let signal = PaymentSignal(source: source, title: source == .wechat ? "微信支付" : "动账通知", body: message)
            let outcome = try await book.receivePayment(signal, now: time)
            XCTAssertEqual(outcome, .accepted)
        }
        let window = PaymentWindow(interval: interval, channel: .only(.wechat), through: now)
        let visible = try await book.paymentInbox().within(window)
        XCTAssertEqual(visible.items.count, 3)
        let draft = try XCTUnwrap(visible.batchDraft)
        XCTAssertEqual(draft.entries.map(\.fen).sorted(), [1200, 2400])
        var altered = draft.entries
        altered[0].fen = 700
        do {
            try await day.save(altered, from: draft)
            XCTFail("Hidden bank line must still be checked for collisions")
        } catch let alert as PaymentOverlap {
            XCTAssertEqual(alert.risks.map(\.source), [.inbox])
        }
        try await day.save(draft.entries, from: draft)
        let hidden = try await book.paymentInbox()
        XCTAssertEqual(hidden.items.map(\.match.fen).sorted(), [500, 700, 2500])
        XCTAssertEqual(day.spending.fen, 3600)
        let remaining = hidden.within(window)
        XCTAssertEqual(remaining.items.map(\.match.direction), [.refund])
        XCTAssertNil(remaining.batchDraft)
    }

    func testApprovalExpiresWhenAnOlderConflictAppearsOrChangesChannel() async throws {
        let now = Date()
        let book = DayBook(url: nil)
        let day = DayModel(book: book)
        try await book.setPaymentSource(.wechat, enabled: true)
        try await book.save([Expense(date: now, title: "甲", fen: 1800, channel: .wechat)])
        _ = try await book.receivePayment(.init(source: .wechat, title: "微信支付", body: "已扣款 12 元"), now: now)
        let pending = try await book.paymentInbox()
        var draft = try XCTUnwrap(pending.items.first?.draft)
        var row = draft.entries[0]
        row.fen = 1800
        func rejection(_ attempt: ExpenseDraft) async throws -> PaymentOverlap {
            do {
                try await day.save([row], from: attempt)
                XCTFail("A new conflict must invalidate prior consent")
                throw BookError.changed
            } catch let alert as PaymentOverlap { return alert }
        }
        let initial = try await rejection(draft)
        XCTAssertEqual(initial.risks.count, 1)
        draft.paymentReview?.confirmedEdits = initial
        var earlier = try await book.save([
            Expense(date: now.addingTimeInterval(-65), title: "乙", fen: 1800, channel: .alipay)
        ])[0]
        let extra = try await rejection(draft)
        XCTAssertEqual(extra.risks.map(\.other.channel), [.wechat, .alipay])
        draft.paymentReview?.confirmedEdits = extra
        earlier.channel = .cash
        try await book.save([earlier])
        let revised = try await rejection(draft)
        XCTAssertEqual(revised.risks.map(\.other.channel), [.wechat, .cash])
        let waiting = try await book.paymentCount()
        XCTAssertEqual(waiting, 1)
        draft.paymentReview?.confirmedEdits = revised
        try await day.save([row], from: draft)
        let all = try await book.list(Expense.self)
        XCTAssertEqual(all.count, 3)
    }

    func testLastPageDeletionAndFilterChangeReturnToAValidPage() async throws {
        let book = DayBook(url: nil)
        let now = Date()
        let day = DayModel(book: book)
        let input = (0...DayModel.pageSize).map { i in
            Expense(date: now, title: "交通 \(i)", fen: Int64(i + 100), kind: .transport, channel: .wechat)
        }
        try await book.save(input)
        await day.refresh(at: now)
        XCTAssertEqual(day.expenses.count, 50)
        for _ in 0..<4 {
            day.moreEntries()
            await day.refresh(at: now)
        }
        XCTAssertEqual(day.selection.start, DayModel.pageSize)
        XCTAssertEqual(day.expenses.count, 1)
        let last = try XCTUnwrap(day.expenses.first)
        day.previousEntries()
        await day.refresh(at: now)
        XCTAssertEqual(day.expenses.count, DayModel.pageSize)
        day.moreEntries()
        await day.refresh(at: now)
        await day.remove(last)
        XCTAssertEqual(day.selection.start, 0)
        XCTAssertEqual(day.spending.count, DayModel.pageSize)
        XCTAssertEqual(day.expenses.count, DayModel.pageSize)
        day.apply(scope)
        await day.refresh(at: now)
        XCTAssertEqual(day.selection.limit, 50)
        XCTAssertEqual(day.spending.count, 0)
    }
}
