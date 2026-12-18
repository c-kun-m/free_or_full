import XCTest
@testable import PhoneAssistant

@MainActor
final class ActivityTests: XCTestCase {
    func testCommandsAndQuantities() throws {
        for (text, title, unit, amount) in [
            ("打卡瑜伽","瑜伽",ActivityUnit.times,100),
            ("记录跑步 3.5 公里","跑步",.kilometers,350),
            ("今天阅读了半小时","阅读",.minutes,3000),
            ("喝水两百毫升","喝水",.milliliters,20000),
            ("记录深蹲三组","深蹲",.sets,300),
            ("记录事项 插花 2 次","插花",.times,200),
            ("记录看书 12 页","看书",.pages,1200)
        ] {
            guard case .activity(let item) = LocalCommand.parse(text) else { XCTFail(text); continue }
            XCTAssertEqual(item.title, title)
            XCTAssertEqual(item.unit, unit)
            XCTAssertEqual(item.amount, Int64(amount))
        }
        let date = Date()
        guard case .activity(let yesterday) = LocalCommand.parse("昨天打卡瑜伽", now: date) else { return XCTFail() }
        XCTAssertTrue(BookPeriod.day.interval(at: date, offset: -1).contains(yesterday.date))
        for bad in ["打卡","打卡跑步 3.999 公里","打卡游泳 1.5 次","打卡练琴 -3 分钟","记录跑步0公里"] {
            guard case .clarify = LocalCommand.parse(bad) else { XCTFail(bad); continue }
        }
        for ordinary in ["我计划跑步三公里", "上周统计支出", "午饭 25 元", "明天提醒我阅读三十分钟", "今天花了多少钱"] {
            if case .activity = LocalCommand.parse(ordinary) { XCTFail(ordinary) }
        }
        XCTAssertEqual(LocalCommand.parse("本月事项统计"), .activityReport(.init(period: .month, offset: 0)))
        XCTAssertEqual(LocalCommand.parse("昨天跑步了多少公里"), .activityReport(.init(period: .day, offset: -1, title: "跑步", unit: .kilometers)))
        XCTAssertEqual(LocalCommand.parse("本周阅读多久"), .activityReport(.init(period: .week, offset: 0, title: "阅读", unit: .minutes)))
        XCTAssertEqual(LocalCommand.parse("统计上周插花几次"), .activityReport(.init(period: .week, offset: -1, title: "插花", countOnly: true)))
    }

    func testQuantitiesNeverMixAndNoOutboxWhenExpenseSyncEnabled() async throws {
        let book = DayBook(url: nil)
        try await book.enableMirror(binding: "test")
        let day = DayModel(book: book)
        let date = Date()
        let interval = BookPeriod.day.interval(at: date)
        let original = "今天喝水 500 毫升"
        let action = try XCTUnwrap(LocalCommand.parse(original, now: date))
        await day.command(action, original: original, at: date)
        let draft = try XCTUnwrap(day.activityDraft)
        let initial = try await book.activities(interval)
        XCTAssertTrue(initial.isEmpty)
        let saved = try await book.save([draft.item])
        _ = try await book.save([draft.item])
        let peer = DayActivity(date: date, title: "喝水", unit: .cups, amount: 200)
        let boundary = DayActivity(date: interval.end, title: "喝水", unit: .cups, amount: 800)
        _ = try await book.save([peer, boundary])
        let groups = try await book.activities(interval)
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups.first(where: { $0.unit == .cups })?.amount, 200)
        let q = try XCTUnwrap(LocalCommand.parse("今天喝水多少毫升"))
        await day.command(q, original: "查询", at: date)
        XCTAssertEqual(day.reply?.text, "今天记录了喝水 500 毫升。")
        let zero = try await book.spending(interval)
        XCTAssertEqual(zero.count, 0)
        let status = try await book.mirrorStatus()
        XCTAssertEqual(status.pending, 0)
        let next = try XCTUnwrap(saved.first)
        try await book.remove(next)
        do { try await book.save([draft.item]); XCTFail("resurrected") } catch { XCTAssertEqual(error as? BookError, .changed) }
        let detail = try await book.activityDetails(interval, title: "喝水", limit: 1, offset: 0)
        XCTAssertEqual(detail.first?.amount, 200)
        let count = ActivityQuery(period: .day, offset: 0, title: "插花", countOnly: true)
            .answer([.init(title: "插花", unit: .times, count: 1, amount: 300)])
        XCTAssertTrue(count.contains("3 次"))
    }

    func testTrendAcrossDSTAndMidnight() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let end = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 10, hour: 12)))
        let book = DayBook(url: nil)
        for i in 0..<7 {
            let span = BookPeriod.day.interval(at: end, offset: i - 6, calendar: calendar)
            let entry = DayActivity(date: span.start, title: "跑步", unit: .kilometers, amount: Int64(i + 1) * 100)
            _ = try await book.save([entry])
        }
        let trend = try await book.activityTrend(.init(title: "跑步", unit: .kilometers, count: 1, amount: 1),
                                                ending: end, calendar: calendar)
        XCTAssertEqual(trend, [100,200,300,400,500,600,700])
    }

    func testActivityTotalsBeyondPageAndTrendLatency() async throws {
        let book = DayBook(url: nil)
        let date = Date()
        let interval = BookPeriod.day.interval(at: date)
        for _ in 0..<20 {
            _ = try await book.save((0..<500).map { _ in DayActivity(date: date, title: "阅读", unit: .minutes) })
        }
        var ms = [Double]()
        for _ in 0..<50 {
            let start = DispatchTime.now().uptimeNanoseconds
            let groups = try await book.activities(interval)
            let group = try XCTUnwrap(groups.first)
            let trend = try await book.activityTrend(group, ending: date)
            ms.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
            XCTAssertEqual(group.amount, 1_000_000)
            XCTAssertEqual(trend.last, group.amount)
            XCTAssertEqual(group.count, 10000)
        }
        ms.sort()
        print(String(format: "iOS activity 10k totals and trend n=50 P50=%.2fms P95=%.2fms", ms[24], ms[47]))
    }
}
