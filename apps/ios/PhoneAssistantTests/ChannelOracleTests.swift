import XCTest
@testable import PhoneAssistant

/// The reference side never uses SQL, SpendingQuestion.intervals, or
/// ChannelSelection.includes. Verify identity and each field as well as sums.
private struct LedgerAudit: Equatable {
    var unexpected = 0
    var missing = 0
    var repeated = 0
    var incorrect = 0

    init() {}

    init(expected: [Expense], observed: [Expense]) {
        var remaining = Dictionary(uniqueKeysWithValues: expected.map { ($0.id, $0) })
        var seen = Set<UUID>()
        for row in observed {
            guard seen.insert(row.id).inserted else { repeated += 1; continue }
            guard let target = remaining.removeValue(forKey: row.id) else { unexpected += 1; continue }
            if row.fen != target.fen || row.channel != target.channel || row.date != target.date ||
                row.kind != target.kind || row.title != target.title { incorrect += 1 }
        }
        missing = remaining.count
    }
}

@MainActor
final class ChannelOracleTests: XCTestCase {
    func testEvaluatorRejectsWrongChannelDateAmountScopeAndDuplicateWithTheSameSum() {
        let first = Expense(title: "午饭", fen: 300, kind: .food, channel: .wechat)
        let second = Expense(title: "地铁", fen: 300, kind: .transport, channel: .wechat)
        let target = [first, second]
        func audit(_ input: [Expense]) -> LedgerAudit { LedgerAudit(expected: target, observed: input) }
        XCTAssertEqual(audit([second, first]), LedgerAudit())
        var row = first
        row.channel = .alipay
        XCTAssertEqual(audit([row, second]).incorrect, 1)
        row = first
        row.date = row.date.addingTimeInterval(-86400)
        XCTAssertEqual(audit([row, second]).incorrect, 1)
        row = first
        row.fen -= 1
        var more = second
        more.fen += 1
        XCTAssertEqual(audit([row, more]).incorrect, 2)
        row = first
        row.kind = .other
        XCTAssertEqual(audit([row, second]).incorrect, 1)
        row = first
        row.id = UUID()
        XCTAssertEqual(audit([row, second]).unexpected, 1)
        XCTAssertEqual(audit([row, second]).missing, 1)
        XCTAssertEqual(audit([second, second]).repeated, 1)
        XCTAssertEqual(audit([second, second]).missing, 1)
        print("PA_CHANNEL evaluator_controls=6")
    }

    func test105IndependentScopesIncludeSpringDSTAndExcludeFutureRows() async throws {
        let book = DayBook(url: nil)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        cal.firstWeekday = 2
        func date(_ month: Int, _ day: Int, _ hour: Int = 0) -> Date {
            cal.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour))!
        }
        // Monday immediately after a 23-hour Sunday.
        let now = date(3, 9, 12)
        let periods: [(BookPeriod, Int, Date, Date)] = [
            (.day, 0, date(3, 9), date(3, 10)),
            (.day, -1, date(3, 8), date(3, 9)),
            (.week, -1, date(3, 2), date(3, 9)),
            (.month, 0, date(3, 1), date(4, 1)),
            (.month, -1, date(2, 1), date(3, 1))
        ]
        let channels: [PaymentChannel?] = [nil, .wechat, .alipay, .bankCard, .cash, .other]
        let dates = [date(2, 1).addingTimeInterval(-1), date(2, 1), date(3, 1).addingTimeInterval(-1), date(3, 1),
                     date(3, 2), date(3, 8).addingTimeInterval(-1), date(3, 8), date(3, 8, 3), date(3, 8, 23),
                     date(3, 9).addingTimeInterval(-1), date(3, 9), now, now.addingTimeInterval(1), date(3, 10)]
        var input = [Expense]()
        for instant in dates {
            for channel in channels {
                for kind in [ExpenseKind.food, .transport, .other] {
                    let i = input.count
                    input.append(Expense(date: instant, title: i % 2 == 0 ? "微信消费" : "合成支出",
                                         fen: Int64(1 + (i * 2137) % 9876), kind: kind, channel: channel))
                }
            }
        }
        try await book.save(input)
        var checked = 0
        var rows = 0
        for (period, offset, start, end) in periods {
            for channel in ChannelSelection.choices {
                for category in [nil, ExpenseKind.food, .transport] {
                    let expected = input.filter { entry in
                        if entry.date < start || entry.date >= end || entry.date > now { return false }
                        if let category, entry.kind != category { return false }
                        switch channel {
                        case .all: return true
                        case .unmarked: return entry.channel == nil
                        case .only(let value): return entry.channel == value
                        }
                    }
                    let q = SpendingQuestion(period: period, offset: offset, category: category, channel: channel, detail: .category)
                    let report = try await book.spendingReport(q, at: now, calendar: cal)
                    let row = try XCTUnwrap(report.rows.first)
                    let range = DateInterval(start: start, end: end)
                    XCTAssertEqual(row.interval, range)
                    XCTAssertEqual(row.totals.count, expected.count)
                    XCTAssertEqual(row.totals.fen, expected.reduce(0) { $0 + $1.fen })
                    if case .only = channel {
                        let unmarked = input.filter { item in
                            item.date >= start && item.date < end && item.date <= now && item.channel == nil &&
                            (category == nil || category == item.kind)
                        }
                        XCTAssertEqual(row.coverage.unmarked, unmarked.count)
                    }
                    var page = [Expense]()
                    for i in stride(from: 0, through: expected.count, by: 7) {
                        let actual = try await book.expensePage(range, filter: q.filter, through: now, limit: 7, offset: i)
                        page += actual
                    }
                    XCTAssertEqual(LedgerAudit(expected: expected, observed: page), LedgerAudit(), "\(q)")
                    XCTAssertEqual(page.map(\.id), expected.sorted {
                        $0.date == $1.date ? $0.id.uuidString > $1.id.uuidString : $0.date > $1.date
                    }.map(\.id))
                    checked += 1
                    rows += page.count
                }
            }
        }
        XCTAssertEqual(checked, 105)
        print("PA_CHANNEL oracle_scopes=\(checked) audited_rows=\(rows)")
    }

    func testLimitedDetailsFilterFirstAndReachAllRowsBeyondOneThousand() async throws {
        let book = DayBook(url: nil)
        let now = Date(timeIntervalSince1970: 1_772_100_000)
        let range = DateInterval(start: now.addingTimeInterval(-5000), duration: 5001)
        var expected = [Expense]()
        for block in 0..<5 {
            var page = [Expense]()
            for index in 0..<500 {
                let item = block * 500 + index
                let row = Expense(date: now.addingTimeInterval(-Double(item)), title: "合成记录", fen: Int64(item + 1),
                                  kind: .food, channel: item < 1200 ? .cash : .wechat)
                page.append(row)
                if item >= 1200 { expected.append(row) }
            }
            try await book.save(page)
        }
        let filter = SpendingFilter(channel: .only(.wechat), category: .food)
        let (first, a, _) = try await book.ledger(range, filter: filter, through: now, limit: 1000)
        let (last, b, _) = try await book.ledger(range, filter: filter, through: now, limit: 1000, offset: 1000)
        XCTAssertEqual(first, last)
        XCTAssertEqual(first.count, 1300)
        XCTAssertEqual(first.fen, expected.reduce(0) { $0 + $1.fen })
        XCTAssertEqual(a.count, 1000)
        XCTAssertEqual(b.count, 300)
        XCTAssertEqual(LedgerAudit(expected: expected, observed: a + b), LedgerAudit())
    }

    func testMonthCorrectionUndoAndRetryAcrossReopenPreserveExactlyOneExpense() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let book = DayBook(url: dir.appending(path: "ledger.sqlite"))
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let start = try XCTUnwrap(cal.date(from: DateComponents(year: 2024, month: 3, day: 1)))
        let q = SpendingQuestion(period: .month, offset: 0, channel: .only(.wechat), detail: .compare(-1))
        func totals() async throws -> [Int64] {
            let report = try await book.spendingReport(q, at: start, calendar: cal)
            return report.rows.map(\.totals.fen)
        }
        let original = Expense(date: start.addingTimeInterval(-1), title: "微信消费", fen: 900, channel: .wechat)
        var edited = try await book.save([original])[0]
        let before = try await totals()
        XCTAssertEqual(before, [0, 900])
        edited.date = start
        edited.title = "午饭"
        edited.kind = .food
        let moved = try await book.save([edited])[0]
        await book.close()
        let retried = try await book.save([edited])
        XCTAssertEqual(retried, [moved])
        let after = try await totals()
        XCTAssertEqual(after, [900, 0])
        let versions = try await book.history(for: moved.id)
        var prior = try XCTUnwrap(versions.first)
        prior.revision = moved.revision
        try await book.save([prior])
        let undo = try await totals()
        XCTAssertEqual(undo, before)
        let rows = try await book.list(Expense.self)
        XCTAssertEqual(rows.count, 1)
        await book.close()
    }
}
