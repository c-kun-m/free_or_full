import XCTest
@testable import PhoneAssistant

final class AdviceWindowTests: XCTestCase {
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = .gmt
        return value
    }
    private var day: Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: 21))! // Monday
    }
    private func at(_ hour: Int, _ minute: Int = 0) -> Date {
        day.addingTimeInterval(TimeInterval(3600 * hour + 60 * minute))
    }
    private func agenda(_ hour: Int, _ minute: Int = 0, rule: RepeatRule = .once) -> AgendaItem {
        AgendaItem(title: "测试行程", date: at(hour, minute), channel: .list, rule: rule, calendar: calendar)
    }
    private func next(_ now: Date, _ entries: [AgendaItem]?,
                      settings: FootprintPreferences = .init()) -> Date? {
        AdvisorPolicy.nextOpening(settings, now: now, entries: entries, calendar: calendar)
    }

    func testConsecutiveOverlappingWindowsAndExactBoundaries() {
        let busy = [agenda(11, 25), agenda(10, 30), agenda(10, 30), agenda(12, 25)]
        XCTAssertEqual(next(at(9, 44), busy), at(9, 44))
        XCTAssertEqual(next(at(9, 45), busy), at(12, 40))
        XCTAssertEqual(next(at(10, 31), busy), at(12, 40))
        XCTAssertEqual(next(at(12, 39), busy), at(12, 40))
        XCTAssertEqual(next(at(12, 40), busy), at(12, 40))
        XCTAssertFalse(AdvisorPolicy.canAsk(.init(), now: at(9, 45), entries: busy, calendar: calendar))
        XCTAssertTrue(AdvisorPolicy.canAsk(.init(), now: at(12, 40), entries: busy, calendar: calendar))
    }

    func testOvernightAndWorkdayRulesRespectTomorrowAndYesterday() {
        XCTAssertEqual(next(at(8), []), at(9))
        XCTAssertEqual(next(at(21), []), at(33))
        XCTAssertEqual(next(at(20, 58), [agenda(21, 10), agenda(33, 15)]), at(33, 30))
        XCTAssertEqual(next(at(21), [agenda(9, 20, rule: .workdays)]), at(33, 35))
        XCTAssertEqual(next(at(4*24+22), [agenda(9, 20, rule: .workdays)]), at(5*24+9))
        var anytime = FootprintPreferences()
        anytime.startHour = 0
        anytime.endHour = 24
        XCTAssertEqual(next(at(0), [agenda(-1, 56)], settings: anytime), at(0, 11))
        XCTAssertEqual(next(at(23, 30), [agenda(24, 5)], settings: anytime), at(24, 20))
    }

    func testInvalidOrSaturatedAgendaNeverSchedulesAndAnExpiredFixCannotComeBack() {
        var broken = agenda(11)
        broken.title = ""
        XCTAssertNil(next(at(7), [broken]))
        XCTAssertNil(next(at(7), nil))
        XCTAssertNil(next(at(7), Array(repeating: agenda(12), count: 1000)))
        var paused = agenda(11)
        paused.paused = true
        var finished = agenda(11)
        finished.finished = true
        XCTAssertEqual(next(at(11), [paused, finished]), at(11))
        var prefs = FootprintPreferences()
        prefs.nearbyAdvice = true
        let point = GeoPoint(30.25,120.15)
        let sample = LocationSample(point: point, accuracy: 40, date: at(10))
        let spot = SavedSpot(name: "测试店", point: point, city: TrailCity("杭州"), kind: .food, savedAt: at(8))
        let busy = [agenda(10, 2)]
        let later = next(at(10), busy)!
        XCTAssertEqual(later, at(10, 17))
        XCTAssertTrue(AdvisorPolicy.nearby(settings: prefs, now: later, approved: true, sample: sample,
                                            entries: busy, spots: [SpotSummary(spot: spot)], calendar: calendar).isEmpty)
    }

    func testNoOpeningInTwoCalendarDaysDoesNotCreateAPoll() {
        var prefs = FootprintPreferences()
        prefs.startHour = 9
        prefs.endHour = 10
        let busy = [agenda(9, 45, rule: .daily)]
        XCTAssertNil(next(at(8), busy, settings: prefs))
        XCTAssertNil(next(at(9, 59), busy, settings: prefs))
    }

    func testAgainstIndependentMinuteGridForMixedBusyIntervals() {
        for seed in 1...96 {
            let start = seed * 97 % 1440
            var prefs = FootprintPreferences()
            prefs.freeMinutes = 15 + seed % 106
            let events = (1...32).map { (seed * 157 + $0 * 463) % 3000 - 30 }
            let meetings = events.map { agenda(0, $0) }
            var expected: Date?
            for minute in start..<2880 {
                let hour = (minute / 60) % 24
                if hour < 9 || hour >= 21 { continue }
                let blocked = events.contains { event in
                    minute >= event - prefs.freeMinutes && minute < event + 15
                }
                if !blocked {
                    expected = at(0, minute)
                    break
                }
            }
            XCTAssertEqual(next(at(0, start), meetings, settings: prefs), expected, "Case \(seed)")
        }
    }
}
