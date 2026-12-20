import XCTest
@testable import PhoneAssistant

@MainActor
final class ChannelPersistenceTests: XCTestCase {
    func testLegacyTitlesAndSourcesDoNotBecomeChannels() async throws {
        let book = DayBook(url: nil)
        let legacy = """
        {"id":"1DC388EB-54F2-4982-B7F3-25ED442D3494","date":721000000,"revision":1,"title":"微信消费","fen":4000,"kind":"餐饮","source":"import"}
        """
        var row = try JSONDecoder().decode(Expense.self, from: Data(legacy.utf8))
        XCTAssertNil(row.channel)
        row.revision = 0
        let saved = try await book.save([row])
        let old = try await book.archive()
        let original = try BookArchive.open(old.bytes, key: old.key)
        XCTAssertEqual(original.version, 1)
        XCTAssertNil(original.expenses.first?.channel)
        let copy = DayBook(url: nil)
        let preview = try await copy.previewArchive(old.bytes, key: old.key)
        XCTAssertEqual(preview.channelCount, 0)
        try await copy.restoreArchive(preview, choice: RestoreChoice())
        let restored = try await copy.list(Expense.self)
        XCTAssertEqual(restored, saved)
        XCTAssertEqual(restored.first?.channelLabel, "未标注")
    }

    func testEncryptedRestoreAndRevisionHistoryKeepChannels() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let book = DayBook(url: dir.appending(path: "ledger.sqlite"))
        let rows = PaymentChannel.allCases.enumerated().map { i, channel in
            Expense(title: "早餐", fen: Int64(100 + i), kind: .food, source: "manual", channel: channel)
        } + [Expense(title: "微信消费", fen: 300, source: "import")]
        let saved = try await book.save(rows)
        var edited = saved[0]
        edited.channel = .cash
        let changed = try await book.save([edited])[0]
        let versions = try await book.history(for: changed.id)
        XCTAssertEqual(versions, [saved[0]])
        var undo = try XCTUnwrap(versions.first)
        undo.revision = changed.revision
        try await book.save([undo])
        await book.close()
        let result = try await book.list(Expense.self)
        XCTAssertEqual(result.count, rows.count)
        for row in rows {
            let item = try XCTUnwrap(result.first { $0.id == row.id })
            XCTAssertEqual(item.channel, row.channel)
            XCTAssertEqual(item.fen, row.fen)
        }
        let file = try await book.archive()
        var data = try BookArchive.open(file.bytes, key: file.key)
        XCTAssertEqual(data.version, 2)
        data.version = 1
        XCTAssertThrowsError(try data.sealed(), "A v1 reader would silently drop channel metadata")
        let target = DayBook(url: nil)
        try await target.enableMirror(binding: "synthetic")
        let preview = try await target.previewArchive(file.bytes, key: file.key)
        XCTAssertEqual(preview.channelCount, PaymentChannel.allCases.count)
        try await target.restoreArchive(preview, choice: RestoreChoice(includeMirror: true))
        let restored = try await target.list(Expense.self)
        for row in rows {
            let copy = try XCTUnwrap(restored.first { $0.id == row.id })
            XCTAssertEqual(copy.channel, row.channel)
            XCTAssertEqual(copy.revision, 1)
        }
        let again = try await target.previewArchive(file.bytes, key: file.key)
        XCTAssertEqual(again.skipped, rows.count)
        let lease = try await target.session("synthetic")
        let batch = try await target.pendingBatch(XCTUnwrap(lease))
        XCTAssertEqual(batch.operations.count, rows.count)
        let wire = String(decoding: try JSONEncoder().encode(batch), as: UTF8.self)
        for key in ["channel", "alipay", "wechat", "bankCard", "cash"] { XCTAssertFalse(wire.contains(key)) }
        await book.close()
    }

    func testBackupSupplementsOnlyExactMatchesAndNeverReversesExplicitClearing() async throws {
        let original = DayBook(url: nil)
        let target = DayBook(url: nil)
        let now = Date()
        let samples = (0..<9).map { _ in
            Expense(date: now, title: "午饭", fen: 2500, kind: .food, source: "import",
                    offsetMinutes: 480, channel: .wechat)
        }
        try await original.save(samples)
        let backup = try await original.archive()
        var existing = samples
        for index in existing.indices { existing[index].channel = nil }
        existing[1].title = "另一笔"
        existing[2].fen = 100
        existing[3].date = now.addingTimeInterval(1)
        existing[4].channel = .cash
        existing[5].channel = .wechat
        existing[6].kind = .transport
        existing[7].source = "manual"
        let saved = try await target.save(existing)
        var deliberatelyCleared = saved[5]
        deliberatelyCleared.channel = nil
        try await target.save([deliberatelyCleared])
        try await target.remove(saved[8])
        let preview = try await target.previewArchive(backup.bytes, key: backup.key)
        XCTAssertEqual(preview.skipped, samples.count)
        XCTAssertEqual(preview.expenseCount, 0)
        XCTAssertEqual(preview.missingChannelCount, 1)
        XCTAssertEqual(RestoreChoice().count(preview), 0)
        let options = RestoreChoice(fillChannels: true)
        try await target.restoreArchive(preview, choice: options)
        let after = try await target.list(Expense.self)
        XCTAssertEqual(after.count, 8)
        XCTAssertEqual(after.filter { $0.channel == .wechat }.map(\.id), [saved[0].id])
        XCTAssertEqual(after.filter { $0.channel == .cash }.map(\.id), [saved[4].id])
        let history = try await target.history(for: saved[0].id)
        XCTAssertEqual(history, [saved[0]])
        let replay = try await target.previewArchive(backup.bytes, key: backup.key)
        XCTAssertEqual(options.count(replay), 0)
    }

    func testStaleSupplementCancelsNewEntriesAndAllChannelFills() async throws {
        let initial = DayBook(url: nil)
        let target = DayBook(url: nil)
        let inputs = (0..<3).map { n in Expense(title: "合成 \(n)", fen: 100, channel: .cash) }
        try await initial.save(inputs)
        let backup = try await initial.archive()
        var existing = Array(inputs.prefix(2))
        existing[0].channel = nil
        existing[1].channel = nil
        let saved = try await target.save(existing)
        let preview = try await target.previewArchive(backup.bytes, key: backup.key)
        XCTAssertEqual(preview.missingChannelCount, 2)
        XCTAssertEqual(preview.expenseCount, 1)
        var edit = saved[1]
        edit.channel = .alipay
        try await target.save([edit])
        do {
            try await target.restoreArchive(preview, choice: RestoreChoice(fillChannels: true))
            XCTFail("A stale preview must not write anything")
        } catch ArchiveProblem.changed {}
        let rows = try await target.list(Expense.self)
        XCTAssertEqual(rows.count, 2)
        XCTAssertFalse(rows.contains { $0.channel == .cash })
        let changed = try await target.previewArchive(backup.bytes, key: backup.key)
        try await target.enableMirror(binding: "replacement")
        do {
            try await target.restoreArchive(changed, choice: RestoreChoice(expenses: false, fillChannels: true))
            XCTFail("Switching computers must invalidate the preview")
        } catch ArchiveProblem.changed {}
    }

    func testBulkTagRestoreAcrossBatchesIsOptInAndAtomicWithNewInserts() async throws {
        let original = DayBook(url: nil)
        let target = DayBook(url: nil)
        for size in [500, 12] {
            let rows = (0..<size).map { n in Expense(title: "备份 \(n)", fen: Int64(n + 1), channel: .other) }
            try await original.save(rows)
            try await target.save(rows.map { row in var value = row; value.channel = nil; return value })
        }
        try await original.save([Expense(title: "新记录", fen: 1, channel: .wechat)])
        let archive = try await original.archive()
        let pending = try await target.previewArchive(archive.bytes, key: archive.key)
        XCTAssertEqual(pending.missingChannelCount, 512)
        let added = try await target.restoreArchive(pending, choice: RestoreChoice())
        XCTAssertEqual(added, 1)
        let again = try await target.previewArchive(archive.bytes, key: archive.key)
        let options = RestoreChoice(fillChannels: true)
        XCTAssertEqual(options.additions(again), 0)
        XCTAssertEqual(options.count(again), 512)
        let count = try await target.restoreArchive(again, choice: options)
        XCTAssertEqual(count, 512)
        let rows = try await target.list(Expense.self, limit: 1000)
        XCTAssertEqual(rows.count, 513)
        XCTAssertTrue(rows.allSatisfy { $0.channel != nil })
    }

    func testBankNeedsAnExplicitChannelAndDoesNotExposeItInDefaultTitle() async throws {
        let cases: [(String, PaymentChannel?)] = [
            ("消费 12 元，交易渠道微信", .wechat),
            ("交易渠道：微信，扣款成功 12 元", .wechat),
            ("消费人民币12元，支付方式：微信支付", .wechat),
            ("微信支付消费人民币12.00元", .wechat),
            ("在微信支付消费 12.00 元，余额 15 元", .wechat),
            ("已扣款 12 元，渠道 微信", .wechat),
            ("借记卡消费人民币12元", nil),
            ("消费 12 元，商户：微信支付体验店", nil),
            ("消费 12 元，非微信支付", nil),
            ("消费 12 元，商户名：微信支付", nil),
            ("消费 12 元，商户名： 微信支付", nil),
            ("消费 12 元，关注公众号 微信支付", nil),
            ("消费 12 元，商户 微信支付", nil),
            ("消费 12 元，关注微信支付服务号", nil),
            ("消费 12 元，渠道：微信支付，交易方式：支付宝", nil),
            ("消费 12 元，支付宝", nil),
            ("消费 12 元，交易渠道微信小程序店铺", nil)
        ]
        let book = DayBook(url: nil)
        try await book.setPaymentSource(.bank, enabled: true)
        let anchor = Date(timeIntervalSince1970: 1_755_000_000)
        for (i, item) in cases.enumerated() {
            let input = PaymentSignal(source: .bank, title: "动账通知", body: item.0)
            let status = try await book.receivePayment(input, now: anchor.addingTimeInterval(Double(i * 180)))
            XCTAssertEqual(status, .accepted, item.0)
            let snapshot = try await book.paymentInbox()
            let proposed = try XCTUnwrap(snapshot.items.first?.expense)
            XCTAssertEqual(proposed.channel, item.1, item.0)
            XCTAssertEqual(proposed.source, "import")
            XCTAssertEqual(proposed.title, "日常消费")
            XCTAssertEqual(proposed.fen, 1200)
        }
        print("PA_CHANNEL bank_examples=\(cases.count)")
    }

    func testTwoSourcesOnePurchaseCanBeClosedWithoutWritingTwice() async throws {
        let book = DayBook(url: nil)
        let day = DayModel(book: book)
        let now = Date(timeIntervalSince1970: 1_772_100_000)
        let delivery = UUID().uuidString
        for source in PaymentSource.allCases {
            try await book.setPaymentSource(source, enabled: true)
            let notice = PaymentSignal(source: source, title: source == .wechat ? "微信支付" : "银行",
                                       body: "实付 25 元，交易渠道微信", deliveryID: delivery)
            let status = try await book.receivePayment(notice, now: now)
            XCTAssertEqual(status, .accepted)
        }
        let inbox = try await book.paymentInbox()
        XCTAssertEqual(inbox.items.count, 2)
        XCTAssertTrue(inbox.items.allSatisfy(\.possibleDuplicate))
        XCTAssertNil(inbox.batchDraft)
        let draft = try XCTUnwrap(inbox.items[0].draft)
        try await day.save(draft.entries, from: draft)
        try await book.dismissPayment(inbox.items[1].id)
        let saved = try await book.list(Expense.self)
        XCTAssertEqual(saved.map(\.fen), [2500])
        XCTAssertEqual(saved.map(\.channel), [.wechat])
        for source in PaymentSource.allCases {
            let notice = PaymentSignal(source: source, title: source == .wechat ? "微信支付" : "银行",
                                       body: "实付 25 元，交易渠道微信", deliveryID: delivery)
            let status = try await book.receivePayment(notice, now: now)
            XCTAssertEqual(status, .replay)
        }
    }

    func testTwoRealPurchasesAtSameTimeAndApprovalCannotChangeChannels() async throws {
        let book = DayBook(url: nil)
        let day = DayModel(book: book)
        try await book.setPaymentSource(.wechat, enabled: true)
        let now = Date()
        for _ in 0..<2 {
            let signal = PaymentSignal(source: .wechat, title: "微信支付", body: "已扣款 3 元", deliveryID: UUID().uuidString)
            let accepted = try await book.receivePayment(signal, now: now)
            XCTAssertEqual(accepted, .accepted)
        }
        let inbox = try await book.paymentInbox()
        XCTAssertNil(inbox.batchDraft)
        let first = try XCTUnwrap(inbox.items.first?.draft)
        try await day.save(first.entries, from: first)
        let remaining = try await book.paymentInbox()
        var second = try XCTUnwrap(remaining.items.first?.draft)
        var proposed = second.entries[0]
        proposed.channel = .bankCard
        do {
            try await day.save([proposed], from: second)
            XCTFail("Expected a new duplicate review")
        } catch let warning as PaymentOverlap {
            second.paymentReview?.confirmedEdits = warning
            proposed.channel = .cash
            do {
                try await day.save([proposed], from: second)
                XCTFail("Changed channel bypassed duplicate review")
            } catch let next as PaymentOverlap {
                XCTAssertNotEqual(warning, next)
                second.paymentReview?.confirmedEdits = next
            }
        }
        try await day.save([proposed], from: second)
        let saved = try await book.list(Expense.self)
        XCTAssertEqual(saved.map(\.fen), [300,300])
        XCTAssertEqual(Set(saved.compactMap(\.channel)), [.wechat,.cash])
    }
}
