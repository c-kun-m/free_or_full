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

    func testAvoidPartialNumbersAndPromotionalOffers() {
        for body in ["已支付 ¥1e3", "消费 ¥2 000元", "消费 ¥10 元起", "扣款￥2元券", "消费 ¥3 元减1元",
                     "消费￥4.5%", "消费 ¥25 元以上", "累计消费25元", "消费50元可享", "总支出10元",
                     "本月消费100元", "昨日共消费50元", "请确认是否已支付 4 元", "未成功扣款 12 元",
                     "请勿向别人提供动态密码，已支付 19 元", "交易密码 123456，已支付 19 元",
                     "拟扣款 10 元", "即刻消费 20 元立减 5 元", "撤回扣款 25 元"] {
            if case .candidate = PaymentFilter.parse(.init(source: .bank, body: body)) {
                XCTFail("Matched incomplete or misleading amount \(body)")
            }
        }
        for body in ["微信支付，实际付款人民币￥12.34元", "微信支付，实付款 12.34 元", "微信支付，扣款金额人民币12.34元",
                     "微信支付，消费人民币 12.34 元，余额 45 元", "微信支付，实付金额为 12.34 元"] {
            XCTAssertEqual(PaymentFilter.parse(.init(source: .bank, body: body)),
                           .candidate(.init(direction: .debit, fen: 1234, isWeChat: true)), body)
        }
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

    func testSkippedSignalCountsAndStorageFailure() async throws {
        let book = DayBook(url: nil)
        try await book.setPaymentSource(.bank, enabled: true)
        for body in ["消费通知", "消费 1 元，扣款 2 元", "OTP", "消费通知", "已支付 25 元"] {
            _ = try await book.receivePayment(.init(source: .bank, body: body))
        }
        let inbox = try await book.paymentInbox()
        XCTAssertEqual(inbox.stats[.bank], PaymentStats(enabled: true, received: 5, accepted: 1, missing: 2, ambiguous: 1))
        XCTAssertEqual(inbox.stats[.bank]?.ignored, 1)
        try await book.clearPayments()
        try await book.setPaymentSource(.bank, enabled: true)
        let empty = try await book.paymentInbox()
        XCTAssertEqual(empty.stats[.bank], PaymentStats(enabled: true))

        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try Data([1]).write(to: folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let broken = DayBook(url: folder.appending(path: "cannot-write.sqlite"))
        let intent = ReceivePaymentIntent()
        intent.source = .bank
        intent.body = bank.body
        let result = await intent.receive(book: broken, available: true)
        XCTAssertEqual(result, .unavailable)
    }

    func testClosedDeliveryIsDeduplicatedForThirtyDays() async throws {
        let book = DayBook(url: nil)
        try await book.setPaymentSource(.wechat, enabled: true)
        var input = paid
        input.deliveryID = UUID().uuidString
        _ = try await book.receivePayment(input)
        let snapshot = try await book.paymentInbox()
        try await book.dismissPayment(XCTUnwrap(snapshot.items.first?.id))
        let now = Date()
        let before = try await book.receivePayment(input, now: now.addingTimeInterval(29 * 86400))
        let after = try await book.receivePayment(input, now: now.addingTimeInterval(31 * 86400))
        XCTAssertEqual(before, .replay)
        XCTAssertEqual(after, .accepted)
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
            try await book.save([edited], accepting: PaymentReview(ids: [credit.id]))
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
            try await book.save([item], accepting: PaymentReview(ids: [item.id]))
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
        XCTAssertEqual(snapshot.stats[.wechat]?.overLimit, 1)
        XCTAssertEqual(snapshot.items.count, DayBook.paymentLimit)
        XCTAssertTrue(snapshot.items.allSatisfy { !$0.hasNotificationDate })
        print("PAYMENT_IN_MEMORY_MS n=\(times.count) p50=\(times.sorted()[149]) p95=\(times.sorted()[284])")
    }

    func testFullInboxWithTenThousandExpensesOnDisk() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "inbox.sqlite")
        let book = DayBook(url: url)
        let start = Date(timeIntervalSince1970: 1_750_000_000)
        let batch = start.addingTimeInterval(10_000 * 60)
        for page in 0..<20 {
            var group = [Expense]()
            for i in 0..<500 {
                let instant = start.addingTimeInterval(Double(page * 500 + i) * 60)
                group.append(Expense(date: page == 19 ? batch : instant, title: "合成消费", fen: 2_500))
            }
            _ = try await book.save(group)
        }
        await book.close() // Include the checkpointed WAL in the file size.
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        print("PA_PAYMENT disk10k bytes=\(try XCTUnwrap(size))")
        // Compare normally spaced transactions and an import where 500
        // historical payments have the same timestamp. Timing excludes UI.
        for (label, time) in [("spread", start.addingTimeInterval(1_000 * 60)), ("cluster", batch)] {
            try await book.setPaymentSource(.wechat, enabled: true)
            var writes = [Double](), reads = [Double]()
            for n in 1...DayBook.paymentLimit {
                var input = paid
                input.body = "实付 \(n).00 元"
                let t = DispatchTime.now().uptimeNanoseconds
                let receipt = try await book.receivePayment(input, now: time)
                let end = DispatchTime.now().uptimeNanoseconds
                XCTAssertEqual(receipt, .accepted)
                writes.append(Double(end - t) / 1e6)
            }
            for n in 0...100 {
                let t = DispatchTime.now().uptimeNanoseconds
                let snapshot = try await book.paymentInbox()
                let end = DispatchTime.now().uptimeNanoseconds
                XCTAssertEqual(snapshot.items.count, DayBook.paymentLimit)
                XCTAssertEqual(snapshot.items.filter(\.possibleDuplicate).map(\.match.fen), [2_500])
                XCTAssertEqual(snapshot.batchDraft?.entries.count, 10)
                if n > 0 { reads.append(Double(end - t) / 1e6) }
            }
            reads.sort()
            writes.sort()
            print("PA_PAYMENT disk10k \(label) inbox=\(DayBook.paymentLimit) write_ms_p95=\(writes[284]) " +
                  "read_n=100 read_ms_p50=\(reads[49]) read_ms_p95=\(reads[94]) read_ms_p99=\(reads[98])")
            try await book.clearPayments()
        }
        await book.close()
    }

    func testBatchExcludesRefundsAndDuplicatesAndPreservesSkippedRows() async throws {
        let book = DayBook(url: nil)
        try await book.setPaymentSource(.wechat, enabled: true)
        try await book.enableMirror(binding: "test-device")
        for n in 1...11 {
            var input = paid
            input.body = "实付 \(n).00 元"
            _ = try await book.receivePayment(input)
        }
        for item in [refund, paid, paid] { _ = try await book.receivePayment(item) }
        let snapshot = try await book.paymentInbox()
        XCTAssertEqual(snapshot.items(matching: .all), snapshot.items)
        XCTAssertEqual(snapshot.items(matching: .ready).count, 11)
        XCTAssertEqual(snapshot.items(matching: .refund).count, 1)
        XCTAssertEqual(snapshot.items(matching: .duplicate).count, 2)
        let batch = try XCTUnwrap(snapshot.batchDraft)
        XCTAssertEqual(batch.entries.count, 10)
        XCTAssertEqual(batch.entries.map(\.id), snapshot.items(matching: .ready).prefix(10).map(\.id))
        XCTAssertFalse(batch.entries.contains { $0.fen == 2500 })
        let skipped = try XCTUnwrap(batch.entries.first)
        try await DayModel(book: book).save(Array(batch.entries.dropFirst()), from: batch)
        let after = try await book.paymentInbox()
        XCTAssertEqual(after.items.count, 5)
        XCTAssertTrue(after.items.contains { $0.id == skipped.id })
        XCTAssertEqual(after.items.filter { $0.match.direction == .refund }.count, 1)
        XCTAssertEqual(after.items.filter(\.possibleDuplicate).count, 2)
        let status = try await book.mirrorStatus()
        XCTAssertEqual(status.pending, 9)
    }

    func testTwoRefundsRemainRefundsRegardlessOfDuplicateHints() async throws {
        let book = DayBook(url: nil)
        try await book.setPaymentSource(.wechat, enabled: true)
        for item in [refund, paid, refund] { _ = try await book.receivePayment(item) }
        let snapshot = try await book.paymentInbox()
        XCTAssertTrue(snapshot.items(matching: .duplicate).isEmpty)
        XCTAssertEqual(snapshot.items(matching: .refund).count, 2)
        XCTAssertTrue(snapshot.items(matching: .refund).allSatisfy(\.possibleDuplicate))
        XCTAssertEqual(snapshot.items(matching: .ready).count, 1)
        XCTAssertNil(snapshot.batchDraft)
    }

    func testBatchBecomesStaleOnSecondSourceAndRollsBackEarlierRows() async throws {
        let book = DayBook(url: nil)
        try await book.setPaymentSource(.wechat, enabled: true)
        try await book.setPaymentSource(.bank, enabled: true)
        let now = Date()
        _ = try await book.receivePayment(paid, now: now)
        _ = try await book.receivePayment(bank, now: now.addingTimeInterval(1))
        let before = try await book.paymentInbox()
        let review = try XCTUnwrap(before.batchDraft)
        _ = try await book.receivePayment(.init(source: .bank, body: "消费人民币 25 元"), now: now)
        do {
            try await DayModel(book: book).save(review.entries, from: review)
            XCTFail("Unseen duplicate warning was bypassed")
        } catch { XCTAssertEqual(error as? BookError, .changed) }
        let saved = try await book.list(Expense.self)
        XCTAssertTrue(saved.isEmpty)
        let after = try await book.paymentInbox()
        XCTAssertEqual(after.items.count, 3)
        XCTAssertNil(after.batchDraft)
        let single = try XCTUnwrap(after.items.first(where: { $0.source == .wechat })?.draft)
        try await DayModel(book: book).save(single.entries, from: single)
        let rows = try await book.list(Expense.self)
        XCTAssertEqual(rows.count, 1)
    }

    func testCorrectedCandidateCannotSilentlyRepeatAnExistingExpense() async throws {
        let book = DayBook(url: nil)
        let now = Date(timeIntervalSince1970: 1_770_000_000)
        _ = try await book.save([Expense(date: now, title: "已登记", fen: 2_000)])
        try await book.setPaymentSource(.wechat, enabled: true)
        _ = try await book.receivePayment(paid, now: now.addingTimeInterval(120))
        let before = try await book.paymentInbox()
        let draft = try XCTUnwrap(before.items.first?.draft)
        var entry = try XCTUnwrap(draft.entries.first)
        entry.fen = 2_000
        do {
            try await DayModel(book: book).save([entry], from: draft)
            XCTFail("A corrected debit at the two-minute boundary was saved without a warning")
        } catch let warning as PaymentOverlap {
            XCTAssertEqual(warning.risks.map(\.source), [.ledger])
            let rows = try await book.list(Expense.self)
            let count = try await book.paymentCount()
            XCTAssertEqual(rows.count, 1)
            XCTAssertEqual(count, 1)
            var approved = draft
            approved.paymentReview?.confirmedEdits = warning
            try await DayModel(book: book).save([entry], from: approved)
            let finished = try await book.list(Expense.self)
            XCTAssertEqual(finished.count, 2)
        }
    }

    func testBatchCannotSilentlyCreateTwoMatchingAmounts() async throws {
        let book = DayBook(url: nil)
        try await book.enableMirror(binding: "test-device")
        try await book.setPaymentSource(.wechat, enabled: true)
        try await book.setPaymentSource(.bank, enabled: true)
        _ = try await book.receivePayment(paid)
        _ = try await book.receivePayment(bank)
        let before = try await book.paymentInbox()
        let draft = try XCTUnwrap(before.batchDraft)
        var edited = draft.entries
        for i in edited.indices { edited[i].fen = 1_750 }
        do {
            try await DayModel(book: book).save(edited, from: draft)
            XCTFail("Conflicting edits within a batch were saved without a warning")
        } catch let warning as PaymentOverlap {
            XCTAssertEqual(warning.risks.map(\.source), [.batch])
            let rows = try await book.list(Expense.self)
            let count = try await book.paymentCount()
            let status = try await book.mirrorStatus()
            XCTAssertTrue(rows.isEmpty)
            XCTAssertEqual(count, 2)
            XCTAssertEqual(status.pending, 0)
            var approved = draft
            approved.paymentReview?.confirmedEdits = warning
            var different = edited
            for i in different.indices { different[i].fen += 1 }
            do {
                try await DayModel(book: book).save(different, from: approved)
                XCTFail("A previous consent covered different amounts")
            } catch let next as PaymentOverlap { XCTAssertNotEqual(next, warning) }
            try await DayModel(book: book).save(edited, from: approved)
            let finalStatus = try await book.mirrorStatus()
            let left = try await book.paymentCount()
            XCTAssertEqual(finalStatus.pending, 2)
            XCTAssertEqual(left, 0)
        }
    }

    func testCorrectionsUsePendingItemsAndTimeWindow() async throws {
        let book = DayBook(url: nil)
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        try await book.setPaymentSource(.wechat, enabled: true)
        try await book.setPaymentSource(.bank, enabled: true)
        _ = try await book.receivePayment(paid, now: now)
        _ = try await book.receivePayment(bank, now: now.addingTimeInterval(1))
        let first = try await book.paymentInbox()
        let draft = try XCTUnwrap(first.batchDraft)
        var entry = try XCTUnwrap(draft.entries.first { $0.fen == 1_250 })
        entry.fen = 2_500
        do {
            try await DayModel(book: book).save([entry], from: draft)
            XCTFail("Skipped item was ignored in the duplicate search")
        } catch let warning as PaymentOverlap {
            XCTAssertEqual(warning.risks.map(\.source), [.inbox])
        }
        entry.date = now.addingTimeInterval(121)
        try await DayModel(book: book).save([entry], from: draft)
        let remaining = try await book.paymentInbox()
        let last = try XCTUnwrap(remaining.items.first?.draft)
        var other = try XCTUnwrap(last.entries.first)
        other.date = now.addingTimeInterval(2)
        do {
            try await DayModel(book: book).save([other], from: last)
            XCTFail("A time-only change bypassed the warning")
        } catch let warning as PaymentOverlap {
            XCTAssertEqual(warning.risks.map(\.source), [.ledger])
        }
    }
}
