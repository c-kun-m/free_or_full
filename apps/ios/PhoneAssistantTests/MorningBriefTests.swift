import XCTest
@testable import PhoneAssistant

final class MorningBriefTests: XCTestCase {
    func testQuietHoursAndOncePerLocalDay() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 8*3600)!
        let date = try XCTUnwrap(cal.date(from: DateComponents(year: 2026, month: 12, day: 19, hour: 7)))
        var plan = BriefingPlan()
        XCTAssertFalse(plan.allows(date, previous: nil, calendar: cal))
        plan.enabled = true
        XCTAssertFalse(plan.allows(date.addingTimeInterval(-1), previous: nil, calendar: cal))
        XCTAssertTrue(plan.allows(date, previous: nil, calendar: cal))
        XCTAssertFalse(plan.allows(date.addingTimeInterval(3600*4), previous: nil, calendar: cal))
        XCTAssertFalse(plan.allows(date, previous: date.addingTimeInterval(-1800), calendar: cal))
        XCTAssertTrue(plan.allows(date, previous: date.addingTimeInterval(-86400), calendar: cal))
        XCTAssertFalse(plan.allows(date, previous: date.addingTimeInterval(10), calendar: cal))
    }
    func testNoReminderForStaleCompletedOrFailedResults() throws {
        let data = #"{"days":[],"runs":[{"id":"r","category":"memory","model":"local","status":"succeeded","manual":false,"started_ms":200,"ended_ms":100000,"source_count":2,"suggestions":0,"changes":0,"memory_state":"pending"}],"queue":{},"held":0,"pending":1,"changes":0,"proposed":0,"generated_ms":100500}"#
        func content(_ json: String, previous: Date? = nil) throws -> String? {
            var brief = MorningBrief()
            brief.include(try JSONDecoder().decode(DreamReport.self, from: Data(json.utf8)), previous: previous)
            return brief.dream
        }
        XCTAssertNotNil(try content(data))
        XCTAssertNil(try content(data, previous: Date(timeIntervalSince1970: 101)))
        XCTAssertNil(try content(data.replacingOccurrences(of: "succeeded", with: "failed")))
        XCTAssertNil(try content(data.replacingOccurrences(of: "100500", with: "120000000")))
        XCTAssertNil(try content(data.replacingOccurrences(of: "memory_state\":\"pending", with: "memory_state\":\"confirmed")))
    }
    @MainActor func testLocalBriefOmitsTitlesAndSpendingUnlessRequested() async throws {
        let daybook = DayBook(url: nil)
        let date = BookPeriod.calendar.startOfDay(for: Date()).addingTimeInterval(8*3600)
        let event = AgendaItem(title: "私密会面", date: date.addingTimeInterval(1800), channel: .list)
        _ = try await daybook.save([event])
        _ = try await daybook.save([Expense(date: date.addingTimeInterval(-86000), title: "午饭", fen: 1500)])
        var plan = BriefingPlan()
        let first = await MorningBrief.build(at: date, plan: plan, previous: nil, book: daybook, api: nil)
        XCTAssertEqual(first.lines.count, 1)
        XCTAssertFalse(first.lines[0].contains("私密"))
        plan.spending = true
        plan.dreams = false
        let second = await MorningBrief.build(at: date, plan: plan, previous: nil, book: daybook, api: nil)
        XCTAssertTrue(second.warnings.isEmpty)
        XCTAssertTrue(second.spent?.contains("15 元") == true)
    }
}
