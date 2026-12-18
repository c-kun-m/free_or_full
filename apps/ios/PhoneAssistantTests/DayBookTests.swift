import XCTest
@testable import PhoneAssistant

@MainActor
final class DayBookTests: XCTestCase {
    let anchor = Date(timeIntervalSince1970: 1_735_718_400) // 2025-01-01 00:00:00 UTC

    func testIntegerMoneyFromSpeech() {
        let cases: [(String, Int64)] = [("15.8",1580), ("十五块八",1580), ("两百零五元",20500),
            ("二十三元五角六分",2356), ("1块2毛",120), ("三点五元",350), ("三毛",30),
            ("零点零一",1), ("5分",5), ("10元4分",1004), ("１２.３０",1230),
            ("¥0.07",7), ("99.00",9900), ("一千二百三十四",123400)]
        for (input, expected) in cases {
            XCTAssertEqual(Yuan.parse(input), expected, input)
            XCTAssertEqual(Yuan.parse(Yuan.text(expected)), expected)
        }
        for bad in ["", ".5", "3.", "0", "负三", "-1", "1.000", "10 3", "10.2.3", "一百二", "亿", "一百零十", "八十十", "1e6", "3..4", "3元元", "3.1分", "0.001", "100000000", "9999999999999999"] {
            XCTAssertNil(Yuan.parse(bad), bad)
        }
    }

    func testLocalIntentsNeverWriteOnAmbiguity() throws {
        guard case let .expenses(rows) = LocalCommand.parse("记一笔，早餐 12.5，打车十五块八，买药3元", now: anchor)
            else { return XCTFail("cannot parse expense list") }
        XCTAssertEqual(rows.map(\.fen), [1250,1580,300])
        XCTAssertEqual(rows.map(\.kind), [.food,.transport,.health])
        XCTAssertEqual(rows.map(\.title), ["早餐","打车","买药"])
        guard case let .expenses(single) = LocalCommand.parse("昨天午饭花了二十五元", now: anchor)
            else { return XCTFail("yesterday") }
        XCTAssertEqual(single.first?.title, "午饭")
        XCTAssertEqual(single.first?.fen, 2500)
        XCTAssertEqual(single.first?.date, BookPeriod.calendar.date(byAdding: .day, value: -1, to: anchor))
        XCTAssertEqual(LocalCommand.parse("本周花了多少钱？"), .spending(.week, 0))
        XCTAssertEqual(LocalCommand.parse("上个月总支出"), .spending(.month, -1))
        XCTAssertEqual(LocalCommand.parse("昨天花了多少"), .spending(.day, -1))
        XCTAssertNil(LocalCommand.parse("帮我分析这周的时间安排"))
        XCTAssertNil(LocalCommand.parse("我的咖啡怎么喝"))
        XCTAssertNil(LocalCommand.parse("明天会下雨吗"))
        for bad in ["记账 买药12.345元", "记账 午饭 3 元，晚饭", "记一笔-20", "记账 30美元",
                    "记一笔 0 元", "记账 午饭12元晚饭25元", "记账 支出 12 34", "记账 100 / 2"] {
            guard case .clarify = LocalCommand.parse(bad) else { XCTFail(bad); continue }
        }
    }

    func testBoundariesFollowLocalMondayAndDaylightSaving() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let spring = try XCTUnwrap(cal.date(from: DateComponents(year: 2025, month: 3, day: 9, hour: 12)))
        let day = BookPeriod.day.interval(at: spring, calendar: cal)
        XCTAssertEqual(day.duration, 23 * 3600)
        let week = BookPeriod.week.interval(at: spring, calendar: cal)
        XCTAssertEqual(cal.component(.weekday, from: week.start), 2)
        XCTAssertEqual(cal.component(.day, from: week.end), 10)
        let month = BookPeriod.month.interval(at: spring, offset: -1, calendar: cal)
        XCTAssertEqual(cal.component(.day, from: month.start), 1)
        XCTAssertEqual(cal.component(.month, from: month.start), 2)
        XCTAssertEqual(cal.component(.month, from: month.end), 3)
    }

    func testPersistRetryEditDeleteAndAtomicRollback() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let book = DayBook(url: folder.appending(path: "book.sqlite"))
        defer { try? FileManager.default.removeItem(at: folder) }
        let a = Expense(date: anchor, title: "早餐", fen: 1599, kind: .food)
        let b = Expense(date: anchor.addingTimeInterval(1), title: "地铁", fen: 300, kind: .transport)
        let end = Expense(date: anchor.addingTimeInterval(86400), title: "次日", fen: 120)
        let day = DateInterval(start: anchor, duration: 86400)
        let first = try await book.save([a,b,end])
        let again = try await book.save([a,b,end])
        XCTAssertEqual(first, again)
        XCTAssertEqual(first[0].revision, 1)
        await book.close()
        let (totals, rows) = try await book.overview(day, count: 1)
        XCTAssertEqual(totals.fen, 1899)
        XCTAssertEqual(totals.count, 2)
        XCTAssertEqual(totals.groups.first?.kind, .food)
        XCTAssertEqual(rows.map(\.id), [b.id])
        var edit = first[0]
        edit.fen = 2399
        let edited = try await book.save([edit])
        XCTAssertEqual(edited.first?.revision, 2)
        var stale = first[0]
        stale.title = "冲突"
        var second = first[1]
        second.fen = 1100
        do { try await book.save([second,stale]); XCTFail("stale write") }
        catch BookError.changed {}
        let rollback = try await book.one(Expense.self, id: b.id)
        XCTAssertEqual(rollback?.fen, 300)
        do { try await book.remove(first[0]); XCTFail("stale delete") }
        catch BookError.changed {}
        try await book.remove(edited[0])
        do { try await book.save([a]); XCTFail("resurrected") }
        catch BookError.changed {}
        do { try await book.save([b,b]); XCTFail("duplicate") }
        catch BookError.duplicate {}
        let result = try await book.spending(day)
        XCTAssertEqual(result.fen, 300)
        await book.close()
    }

    func testCommandPreviewAndDirectSummary() async throws {
        let book = DayBook(url: nil)
        let day = DayModel(book: book)
        let original = "记账 午餐 25 元"
        let command = try XCTUnwrap(LocalCommand.parse(original, now: anchor))
        await day.command(command, original: original, at: anchor)
        let empty = try await book.list(Expense.self)
        XCTAssertTrue(empty.isEmpty)
        let draft = try XCTUnwrap(day.sheet)
        try await day.save(draft.entries, from: draft)
        await day.command(.spending(.day, 0), original: "今天花了多少钱", at: anchor)
        XCTAssertTrue(day.reply?.text.contains("25 元") == true)
        await day.refresh(at: anchor)
        XCTAssertEqual(day.spending.count, 1)
        XCTAssertEqual(day.spending.fen, 2500)
        let entry = try XCTUnwrap(day.expenses.first)
        await day.remove(entry)
        await day.refresh(at: anchor)
        XCTAssertTrue(day.expenses.isEmpty)
    }

    func testIndexedOverviewWithTenThousandEntries() async throws {
        let book = DayBook(url: nil)
        for block in 0..<20 {
            var items = [Expense]()
            for index in 0..<500 {
                items.append(Expense(date: anchor.addingTimeInterval(TimeInterval(block * 500 + index) * 60),
                                     title: "午餐", fen: 1234, kind: .food))
            }
            try await book.save(items)
        }
        let day = DateInterval(start: anchor, duration: 86400)
        let week = DateInterval(start: anchor, duration: 86400 * 7)
        let all = try await book.spending(week)
        XCTAssertEqual(all.fen, 12_340_000)
        var samples: [Double] = []
        for index in 0...100 {
            let start = DispatchTime.now().uptimeNanoseconds
            let (total, rows) = try await book.overview(day, count: 50)
            let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
            XCTAssertEqual(total.count, 1440)
            XCTAssertEqual(rows.count, 50)
            if index > 0 { samples.append(ms) }
        }
        samples.sort()
        print(String(format: "iOS daybook 10k n=100 P50=%.3fms P95=%.3fms P99=%.3fms", samples[49], samples[94], samples[98]))
        XCTAssertLessThan(samples[94], 500)
    }

    func testCorrectionsArePreviewedPersistAcrossLaunchAndForgetOnDeletion() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let book = DayBook(url: directory.appending(path: "expenses.sqlite"))
        let day = DayModel(book: book)
        guard case let .expenses(entries) = LocalCommand.parse("午饭 38", now: anchor) else { return XCTFail() }
        let initial = try await book.save(entries)
        let message = "把午饭改成 28"
        let change = try XCTUnwrap(LocalCommand.parse(message, now: anchor))
        await day.command(change, original: message, at: anchor)
        let draft = try XCTUnwrap(day.sheet)
        XCTAssertEqual(draft.prior?.fen, 3800)
        XCTAssertEqual(draft.entries.first?.fen, 2800)
        let original = try await book.one(Expense.self, id: initial[0].id)
        XCTAssertEqual(original, initial[0])
        try await day.save(draft.entries, from: draft)
        try await day.save(draft.entries, from: draft)
        await book.close()
        let next = DayModel(book: book)
        let query = try XCTUnwrap(LocalCommand.parse("今天花了多少钱"))
        await next.command(query, original: "", at: anchor)
        XCTAssertTrue(next.reply?.text.contains("28 元") == true)
        let past = try await book.history(for: initial[0].id)
        XCTAssertEqual(past, initial)
        let current = try await book.list(Expense.self)
        XCTAssertEqual(current.count, 1)
        XCTAssertEqual(current[0].revision, 2)
        try await book.remove(current[0])
        let after = try await book.history(for: initial[0].id)
        XCTAssertTrue(after.isEmpty)
        await book.close()
    }
    func testTwoLunchesOfferAlternativesWithoutMutation() async throws {
        let book = DayBook(url: nil)
        let day = DayModel(book: book)
        let before = try await book.save([
            Expense(date: anchor, title: "午餐", fen: 3000), Expense(date: anchor.addingTimeInterval(60), title: "午饭", fen: 1350),
            Expense(date: anchor.addingTimeInterval(-86400), title: "午餐", fen: 1000)
        ])
        let message = "把午餐改成二十八"
        await day.command(try XCTUnwrap(LocalCommand.parse(message)), original: message, at: anchor)
        let options = try XCTUnwrap(day.alternatives)
        XCTAssertEqual(options.matches.map(\.fen), [1350, 3000])
        XCTAssertNil(day.sheet)
        let unchanged = try await book.list(Expense.self)
        XCTAssertEqual(unchanged.map(\.fen), [1350,3000,1000])
        let edit = options.edit(before[0])
        try await day.save(edit.entries, from: edit)
        let updated = try await book.list(Expense.self)
        XCTAssertEqual(updated.map(\.fen), [1350,2800,1000])
        guard case .clarify = LocalCommand.parse("午餐改成 13.111 元") else { return XCTFail() }
    }

    func testConcurrentRetriesAreIdempotent() async throws {
        let book = DayBook(url: nil)
        let draft = Expense(title: "茶", fen: 875, kind: .food)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<20 {
                group.addTask { _ = try await book.save([draft]) }
            }
            try await group.waitForAll()
        }
        let found = try await book.list(Expense.self)
        XCTAssertEqual(found.count, 1)
    }
}
