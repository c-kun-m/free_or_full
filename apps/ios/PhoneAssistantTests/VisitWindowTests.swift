import XCTest
@testable import PhoneAssistant

@MainActor
final class VisitWindowTests: XCTestCase {
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = .gmt
        return value
    }
    private func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }
    private var here: GeoPoint { GeoPoint(30.25, 120.15) }
    private var february: VisitWindow { VisitWindow(.month, at: date(2024, 2, 14), calendar: calendar)! }
    private func database() -> FootprintStore {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return FootprintStore(root: root)
    }

    func testCalendarBoundariesLeapYearTimezoneAndNextPeriodGate() throws {
        let end = date(2024, 3, 31)
        let previous = try XCTUnwrap(VisitWindow(.month, at: end, offset: -1, calendar: calendar))
        XCTAssertEqual(previous, february)
        XCTAssertEqual(previous.bounds.start, date(2024, 2, 1))
        XCTAssertEqual(previous.bounds.end, date(2024, 3, 1))
        let current = try XCTUnwrap(previous.shifted(by: 1, now: end, calendar: calendar))
        XCTAssertEqual(current.caption, "2024年3月")
        XCTAssertNil(current.shifted(by: 1, now: end, calendar: calendar))
        XCTAssertEqual(current.shifted(by: -1, now: end, calendar: calendar), previous)
        let december = try XCTUnwrap(VisitWindow(.week, at: date(2025, 1, 1), calendar: calendar))
        XCTAssertEqual(december.bounds.start, date(2024, 12, 30))
        XCTAssertEqual(december.bounds.end, date(2025, 1, 6))
        XCTAssertEqual(december.caption, "2024年12月30日 – 2025年1月5日")
        var local = calendar
        local.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let spring = try XCTUnwrap(VisitWindow(.day, at: date(2024, 3, 10, hour: 15), calendar: local))
        let autumn = try XCTUnwrap(VisitWindow(.day, at: date(2024, 11, 3, hour: 15), calendar: local))
        XCTAssertEqual(spring.bounds.duration, 23 * 3600)
        XCTAssertEqual(autumn.bounds.duration, 25 * 3600)
        XCTAssertEqual(spring.shifted(by: 1, now: end, calendar: local)?.bounds.start, spring.bounds.end)
    }

    func testVisitCountIsNotBookmarkCountAndHistoryDoesNotLeakBetweenMonths() async throws {
        let db = database()
        let period = february
        let tea = try await db.saveSpot(SavedSpot(name: "茶坊", point: here, city: TrailCity("杭州")))
        let coffee = try await db.saveSpot(SavedSpot(name: "咖啡", point: here, city: TrailCity("杭州")))
        let unknown = try await db.saveSpot(SavedSpot(name: "待核对地址", point: here))
        let other = try await db.saveSpot(SavedSpot(name: "另一家", point: here, city: TrailCity("绍兴")))
        let start = period.bounds.start, end = period.bounds.end, last = end.addingTimeInterval(-0.00025)
        try await db.saveNote(TravelNote(spotID: tea.id, date: start.addingTimeInterval(-1), text: "元旦旧记录"))
        try await db.saveNote(TravelNote(spotID: tea.id, date: start, text: "窗边座位"))
        try await db.saveNote(TravelNote(spotID: tea.id, date: last, text: "再次到访"))
        try await db.saveNote(TravelNote(spotID: tea.id, date: end, text: "新月记录"))
        try await db.saveNote(TravelNote(spotID: tea.id, date: start, visited: false, text: "只写笔记"))
        try await db.saveNote(TravelNote(spotID: coffee.id, date: start.addingTimeInterval(60)))
        try await db.saveNote(TravelNote(spotID: unknown.id, date: start.addingTimeInterval(120)))
        try await db.saveNote(TravelNote(spotID: other.id, date: start, visited: false, text: "下次想去"))
        try await db.saveNote(TravelNote(date: start, city: TrailCity("宁波"), point: here, origin: .manual))
        try await db.saveNote(TravelNote(date: end, city: TrailCity("绍兴"), point: here, origin: .manual))
        let all = try await db.snapshot()
        XCTAssertEqual(all.visitCount, 8)
        let scoped = try await db.visits(during: period)
        XCTAssertEqual(scoped.window, period)
        XCTAssertEqual(scoped.visitCount, 5)
        XCTAssertEqual(scoped.spots.map(\.id), [tea.id, unknown.id, coffee.id])
        XCTAssertEqual(scoped.cities.map(\.city.title), ["杭州", "宁波"])
        XCTAssertEqual(scoped.cities.first?.count, 3)
        XCTAssertEqual(scoped.cities.first?.first, start)
        let expectedLast = end.timeIntervalSince1970 - 0.001
        XCTAssertEqual(try XCTUnwrap(scoped.cities.first?.last).timeIntervalSince1970, expectedLast, accuracy: 0.000001)
        XCTAssertEqual(scoped.saved(tea.id)?.visits, 2)
        XCTAssertEqual(scoped.saved(tea.id)?.earliest, start)
        XCTAssertEqual(try XCTUnwrap(scoped.saved(tea.id)?.latest).timeIntervalSince1970, expectedLast, accuracy: 0.000001)
        let march = try XCTUnwrap(period.shifted(by: 1, now: end, calendar: calendar))
        let next = try await db.visits(during: march)
        XCTAssertEqual(next.saved(tea.id)?.visits, 1)
        XCTAssertEqual(next.saved(tea.id)?.earliest, end)
        XCTAssertEqual(next.visitCount, 2)
        for phrase in ["元旦旧记录", "新月记录", "只写笔记", "下次想去", "窗边"] {
            let request = try XCTUnwrap(TrailNoteLookup(phrase, in: scoped, active: true))
            let result = try await request.execute(in: db)
            XCTAssertEqual(result.spots, phrase == "窗边" ? [tea.id] : [])
        }
        let single = VisitHistoryQuery(name: "茶坊", detail: .count)
        let answer = try await db.answer(.review(.init(window: period, focus: .history(single))))
        XCTAssertEqual(answer.text, "2024年2月，「茶坊」有 2 条到访记录。")
        XCTAssertEqual(answer.trail, .review(period))
        let outside = VisitHistoryQuery(name: "绍兴", detail: .count)
        let none = try await db.answer(.review(.init(window: period, focus: .history(outside))))
        XCTAssertTrue(none.text.contains("没找到"))
        XCTAssertFalse(none.text.contains("1 条到访记录"))
        let again = try await db.snapshot()
        XCTAssertEqual(again.spots, all.spots)
        XCTAssertEqual(again.cities, all.cities)
        XCTAssertNil(again.window)
        XCTAssertTrue(scoped.pending.isEmpty)
    }

    func testCityPinComesFromTheActualPeriodAndEditsRetireOldAnswers() async throws {
        let db = database(), period = february
        let city = TrailCity("杭州")
        let before = TravelNote(date: date(2024, 1, 1), city: city, point: .init(30.1,120.1), origin: .manual)
        try await db.saveNote(before)
        let record = try await db.saveNote(TravelNote(date: period.bounds.start, city: city, point: here, origin: .confirmed))
        let data = try await db.visits(during: period)
        XCTAssertEqual(data.cities.first?.point, here)
        let request = SavedTrailQuery.review(VisitRecapQuery(window: period, focus: .cities))
        let answer = try await db.answer(request)
        XCTAssertEqual(answer.text, "2024年2月，有 1 座城市的到访记录，杭州。")
        XCTAssertEqual(answer.trail, .review(period))
        let all = try await db.snapshot()
        XCTAssertFalse(request.answer(in: all).allowAutomaticRead)
        try await db.remove(note: record)
        await db.close()
        let empty = try await db.answer(request)
        XCTAssertEqual(empty.text, "2024年2月，没有找到城市到访记录。")
        XCTAssertEqual(empty.trail, .review(period))
    }

    func testPeriodQuestionsAreLocalAndOnlySpecificReadOnlyFormsMayBeSpoken() {
        let samples: [(String, VisitWindow.Unit, VisitRecapQuery.Focus)] = [
            ("小管家，请看看我上个月去过哪些城市？", .month, .cities),
            ("这个星期我都去了哪里", .week, .summary),
            ("今年去过几家店", .year, .places),
            ("回顾昨天的足迹", .day, .summary),
            ("今年我去了多少座城市", .year, .cities),
            ("本月足迹地图", .month, .summary),
            ("上周我到访过哪些收藏地点", .week, .places),
            ("我上个月去过杭州几次", .month, .history(VisitHistoryQuery(name: "杭州", detail: .count))),
            ("去年我去了多少次茶坊", .year, .history(VisitHistoryQuery(name: "茶坊", detail: .count)))
        ]
        for (text, unit, focus) in samples {
            guard case .review(let query) = TrailIntent.parse(text) else { XCTFail(text); continue }
            XCTAssertEqual(query.window.unit, unit)
            XCTAssertEqual(query.focus, focus)
            XCTAssertNil(SavedTrailQuery.spoken(text, enabled: false))
        }
        guard case .review = SavedTrailQuery.spoken("去年去过哪些城市", enabled: true) else { return XCTFail("voice") }
        for text in ["昨天我收藏了哪些店铺", "把上月到访记录发给家人", "清空今年的足迹", "过去30天我去了哪些城市",
                     "上周去过几次杭州，分享给家人", "上个月去过哪些城市，分享出去", "今年点亮了哪些城市", "去年去了哪些城市的照片"] {
            guard case .clarify = TrailIntent.parse(text) else { XCTFail(text); continue }
            XCTAssertNil(SavedTrailQuery.spoken(text, enabled: true))
        }
        for text in ["我上个月花了多少钱", "上周运动了几次", "今天我去了理发店消费88元", "明天九点提醒我出门"] {
            XCTAssertNil(TrailIntent.parse(text), text)
        }
    }

    func testVoiceAnswerNeverIncludesAddressesTagsOrUnvisitedRows() async throws {
        let db = database(), period = february
        for n in 0..<6 {
            let saved = try await db.saveSpot(SavedSpot(name: "店\(n)", point: here, address: "私人地址", tags: ["私密标签"]))
            try await db.saveNote(TravelNote(spotID: saved.id, date: period.bounds.start.addingTimeInterval(Double(n)),
                                             visited: n != 5, text: "私人备注"))
        }
        let answer = try await db.answer(.review(VisitRecapQuery(window: period, focus: .places)))
        XCTAssertEqual(answer.text, "2024年2月，去过 5 个收藏地点，店4、店3、店2等。")
        let summary = try await db.answer(.review(VisitRecapQuery(window: period, focus: .summary)))
        XCTAssertEqual(summary.text, "2024年2月，共 5 条到访记录，涉及 0 座城市、5 个收藏地点。")
    }
}
