import XCTest
@testable import PhoneAssistant

@MainActor
final class SpendingReportTests: XCTestCase {
    private func question(_ text: String) throws -> SpendingQuestion {
        guard case .spendingReport(let q) = LocalCommand.parse(text) else {
            XCTFail("Did not parse \(text)")
            throw BookError.invalid
        }
        return q
    }

    private func at(_ year: Int, _ month: Int, _ day: Int, in calendar: Calendar) throws -> Date {
        try XCTUnwrap(calendar.date(from: .init(year: year, month: month, day: day)))
    }

    func testScopedSpendingQuestionsNeverProduceAnUnfilteredTotal() throws {
        let cases = ["这周比上周多花了多少钱", "上周和这周花了多少", "这个月比上个月少花了多少",
                     "昨天比今天支出多少", "昨天和前天总支出", "今天和昨天总共花了多少钱",
                     "今天餐饮花了多少钱", "本月交通支出多少", "上个月的日用总支出",
                     "今天咖啡花了多少钱", "今天午饭和晚饭花了多少钱", "今天在哪儿花了多少钱",
                     "今天哪一笔花了多少钱", "前天和昨天餐饮花了多少钱", "今天午饭比昨天花了多少钱"]
        var wrong = [String]()
        for phrase in cases {
            if case .spending = LocalCommand.parse(phrase) { wrong.append(phrase) }
        }
        print("PA_SCOPE scoped=\(cases.count) silent_total=\(wrong.count)")
        XCTAssertEqual(wrong, [])
    }

    func testUnderstandOrClarifyAllScopes() throws {
        let cases: [(String, SpendingQuestion)] = [
            ("这周比上周多花了多少钱", .init(period: .week, offset: 0, detail: .compare(-1))),
            ("上周和这周花了多少", .init(period: .week, offset: -1, detail: .separate(0))),
            ("这个月比上个月少花了多少", .init(period: .month, offset: 0, detail: .compare(-1))),
            ("昨天比今天支出多少", .init(period: .day, offset: -1, detail: .compare(0))),
            ("昨天和前天总支出", .init(period: .day, offset: -1, detail: .together(-2))),
            ("今天和昨天总共花了多少钱", .init(period: .day, offset: 0, detail: .together(-1))),
            ("今天餐饮花了多少钱", .init(period: .day, offset: 0, category: .food, detail: .category)),
            ("本月交通支出多少", .init(period: .month, offset: 0, category: .transport, detail: .category)),
            ("本周微信支付花了多少", .init(period: .week, offset: 0, channel: .only(.wechat), detail: .category)),
            ("上个月的日用总支出", .init(period: .month, offset: -1, category: .daily, detail: .category)),
            ("前天和昨天餐饮花了多少钱", .init(period: .day, offset: -2, category: .food, detail: .separate(-1))),
            ("给我一份上周支出简报", .init(period: .week, offset: -1, detail: .brief)),
            ("请告诉我本月的消费简报。", .init(period: .month, offset: 0, detail: .brief)),
            ("上个月的交通支出报告", .init(period: .month, offset: -1, category: .transport, detail: .brief))
        ]
        for (phrase, expected) in cases { XCTAssertEqual(try question(phrase), expected, phrase) }
        for unsupported in ["今天咖啡花了多少钱", "今天午饭和晚饭花了多少钱", "今天在哪儿花了多少钱",
                            "今天哪一笔花了多少钱", "今天午饭比昨天花了多少钱", "昨天和上个月花了多少钱",
                            "昨天和昨日总支出", "今天和昨天还有前天花了多少", "本周微信和支付宝花了多少",
                            "给我一份下个月的支出简报", "这个月餐饮和交通花了多少钱", "昨天与今天退款多少钱"] {
            guard case .clarify = LocalCommand.parse(unsupported) else { return XCTFail(unsupported) }
        }
        let command = try XCTUnwrap(LocalCommand.parse("上周支出简报"))
        XCTAssertEqual(WakeWindow.query("上周支出简报", enabled: true), command)
        XCTAssertNil(WakeWindow.query("上周支出简报", enabled: false))
        XCTAssertEqual(WakeWindow.query("本月微信支付花了多少", enabled: true),
                       .spendingReport(.init(period: .month, offset: 0, channel: .only(.wechat), detail: .category)))
        XCTAssertNil(WakeWindow.query("本月微信和支付宝花了多少", enabled: true))
    }

    func testLeapMonthBoundaryCorrectionsAndUnconfirmedSignals() async throws {
        let book = DayBook(url: nil)
        var calendar = BookPeriod.calendar
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let january = try at(2024, 1, 1, in: calendar)
        let february = try at(2024, 2, 1, in: calendar)
        let march = try at(2024, 3, 1, in: calendar)
        let now = try at(2024, 3, 31, in: calendar)
        let rows = try await book.save([
            Expense(date: january.addingTimeInterval(-1), title: "忽略", fen: 500),
            Expense(date: january, title: "样本", fen: 180_000, kind: .food),
            Expense(date: february, title: "私密名称", fen: 114_000, kind: .transport),
            Expense(date: march.addingTimeInterval(-0.001), title: "样本", fen: 114_000, kind: .food),
            Expense(date: march, title: "样本", fen: 250),
            Expense(date: now, title: "样本", fen: 605),
            Expense(date: now.addingTimeInterval(1), title: "未来", fen: 900)
        ])
        try await book.setPaymentSource(.wechat, enabled: true)
        for message in ["实付 100.00 元", "退款成功 3.00 元"] {
            let outcome = try await book.receivePayment(.init(source: .wechat, title: "微信支付", body: message), now: february)
            XCTAssertEqual(outcome, .accepted)
        }
        let q = try question("上月支出简报")
        let snapshot = try await book.spendingReport(q, at: now, calendar: calendar)
        let result = snapshot.text
        XCTAssertEqual(snapshot.rows.map(\.interval), [DateInterval(start: february, end: march),
                                                       DateInterval(start: january, end: february)])
        XCTAssertEqual(snapshot.rows.map(\.totals.fen), [228_000, 180_000])
        XCTAssertEqual(snapshot.timeZone.identifier, "Asia/Shanghai")
        XCTAssertEqual(result, "上月已记 2 笔，2280 元。上上月已记 1 笔，1800 元。上月比上上月多 480 元，环比增加26.67%。2 类并列最高，各 1140 元。")
        let pending = try await book.paymentCount()
        XCTAssertEqual(pending, 2)
        var changed = rows[2]
        changed.fen = 1_070
        _ = try await book.save([changed])
        let update = try await book.spendingReport(q, at: now, calendar: calendar).text
        XCTAssertEqual(snapshot.rows.first?.totals.fen, 228_000)
        XCTAssertTrue(update.contains("1150.70 元"))
        XCTAssertTrue(update.contains("少 649.30 元，环比减少36.07%"))
        XCTAssertTrue(update.contains("餐饮最多"))
        try await book.remove(rows[3])
        let typed = try await book.spendingReport(question("上个月餐饮支出多少"), at: now, calendar: calendar)
        XCTAssertEqual(typed.text, "上月餐饮暂无记录。")
        XCTAssertEqual(typed.rows.count, 1)
        XCTAssertEqual(typed.rows.first?.totals.groups, [])
        let running = try await book.spendingReport(question("这个月支出简报"), at: now, calendar: calendar).text
        XCTAssertTrue(running.contains("本月截至现在已记 2 笔，8.55 元。"))
        XCTAssertTrue(running.contains("当前周期尚未结束"))
        XCTAssertFalse(running.contains("%"))
        XCTAssertFalse(running.contains("私密名称"))
    }

    func testViewsAreSeparateAndNeverAssumeAnEmptyPeriodCostZero() async throws {
        let book = DayBook(url: nil)
        var calendar = BookPeriod.calendar
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let yesterday = try at(2025, 3, 9, in: calendar)
        let today = try at(2025, 3, 10, in: calendar)
        let now = today.addingTimeInterval(120)
        _ = try await book.save([
            Expense(date: yesterday, title: "样本", fen: 999, kind: .daily),
            Expense(date: today.addingTimeInterval(-1), title: "样本", fen: 1, kind: .food),
            Expense(date: today, title: "样本", fen: 1, kind: .food)
        ])
        func read(_ prompt: String) async throws -> String {
            try await book.spendingReport(question(prompt), at: now, calendar: calendar).text
        }
        let compared = try await read("今天比昨天多花了多少钱")
        XCTAssertTrue(compared.contains("今天比昨天少 9.99 元"))
        let combined = try await read("今天和昨天总共花了多少钱")
        XCTAssertTrue(combined.contains("已记合计 10.01 元"))
        let separate = try await read("昨天和今天分别花了多少")
        XCTAssertFalse(separate.contains("合计"))
        let food = try await read("今天比昨天餐饮花了多少钱")
        XCTAssertTrue(food.contains("已记金额相同"))
        let noPrevious = try await read("昨天支出简报")
        XCTAssertTrue(noPrevious.contains("前天暂无记录。记录不足，无法比较。"))
        XCTAssertFalse(noPrevious.contains("%"))
        let monday = try await read("上周支出简报")
        XCTAssertTrue(monday.contains("上周已记 2 笔，10 元"))
    }

    func testRatesAgainstAnIndependentIntegerOracle() throws {
        let report = try question("上周支出简报")
        func total(_ value: Int64) -> Spending {
            Spending(groups: [.init(kind: .daily, count: 1, fen: value)])
        }
        var state: UInt64 = 501
        func amount() -> Int64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1
            return Int64(state % 999_999) + 1
        }
        var pairs: [(Int64, Int64)] = [(1, 1), (1, 3), (4, 3), (20_001, 20_000),
                                       (20_000_001, 20_000_000), (Yuan.maximum, 1), (1, Yuan.maximum)]
        for _ in 0..<1000 { pairs.append((amount(), amount())) }
        for (now, previous) in pairs {
            let answer = try report.answer([total(now), total(previous)])
            if now == previous {
                XCTAssertTrue(answer.contains("已记金额相同。"))
                XCTAssertFalse(answer.contains("%"))
                continue
            }
            // Compute the percentage in hundredths with integer division,
            // independently of the Decimal calculation used for presentation.
            let points = (abs(now - previous) * 10_000 + previous/2) / previous
            var value = String(points / 100)
            if points % 100 != 0 {
                value += "." + String(points / 10 % 10)
                if points % 10 != 0 { value += String(points % 10) }
            }
            if points == 0 { value = "不足 0.01" }
            let expected = "环比" + (now > previous ? "增加" : "减少") + value + "%"
            XCTAssertTrue(answer.contains(expected), "\(answer) expected \(expected)")
        }
        print("PA_SCOPE checked_rates=\(pairs.count)")
    }

    func testDiskReportUsesAllTenThousandRowsWithoutMaterializingEntries() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let book = DayBook(url: folder.appending(path: "summary.sqlite"))
        let calendar = BookPeriod.calendar
        let today = try at(2026, 1, 5, in: calendar)
        let start = try at(2025, 11, 1, in: calendar)
        let second = try at(2025, 12, 1, in: calendar)
        for page in 0..<20 {
            var items: [Expense] = []
            for n in 0..<500 {
                let i = page * 500 + n
                let cycle = i < 5_000 ? start : second
                let date = cycle.addingTimeInterval(Double(i) * 10)
                items.append(Expense(date: date, title: "不可带到回答", fen: i < 5_000 ? 2 : 3,
                                     kind: i % 2 == 0 ? .food : .other))
            }
            _ = try await book.save(items)
        }
        let q = try question("上个月支出简报")
        var reads = [Double]()
        for n in 0...100 {
            let t = DispatchTime.now().uptimeNanoseconds
            let answer = try await book.spendingReport(q, at: today, calendar: calendar).text
            let end = DispatchTime.now().uptimeNanoseconds
            XCTAssertEqual(answer, "上月已记 5000 笔，150 元。上上月已记 5000 笔，100 元。上月比上上月多 50 元，环比增加50%。2 类并列最高，各 75 元。")
            if n > 0 { reads.append(Double(end - t)/1e6) }
        }
        let day = DayModel(book: book)
        await day.command(.spendingReport(q), original: "上个月支出简报", at: today)
        XCTAssertEqual(day.reply?.period, .month)
        XCTAssertEqual(day.reply?.offset, -1)
        XCTAssertTrue(day.reply?.text.contains("环比增加50%") == true)
        XCTAssertEqual(day.reply?.report?.text, day.reply?.text)
        XCTAssertEqual(day.reply?.report?.rows.map(\.totals.count), [5_000, 5_000])
        XCTAssertTrue(day.expenses.isEmpty)
        reads.sort()
        print("PA_SCOPE disk10k n=100 ms_p50=\(reads[49]) ms_p95=\(reads[94]) ms_p99=\(reads[98])")
        await book.close()
    }
}
