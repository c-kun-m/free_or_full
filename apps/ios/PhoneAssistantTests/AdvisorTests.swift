import XCTest
@testable import PhoneAssistant

@MainActor
final class AdvisorTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_766_232_000) // deterministic noon for the injected calendar below
    let here = GeoPoint(30.25,120.15)
    var cal: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .gmt
        return cal
    }
    var settings: FootprintPreferences {
        var value = FootprintPreferences()
        value.nearbyAdvice = true
        value.researchAdvice = true
        value.researchBinding = "paired"
        value.startHour = 0
        value.endHour = 24
        value.activeAt = now.addingTimeInterval(-3600)
        return value
    }
    var fix: LocationSample { LocationSample(point: here, accuracy: 15, date: now) }
    func item(_ name: String, meters: Double) -> SavedSpot {
        SavedSpot(name: name, point: GeoPoint(here.latitude + meters / 111_000, here.longitude),
                  city: TrailCity("杭州"), kind: .food, savedAt: now.addingTimeInterval(-80_000))
    }

    func database() -> FootprintStore {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return FootprintStore(root: root)
    }

    func testRestoringCorruptLimitsDisablesCollectionAndNeverMakesAnInvalidStepper() throws {
        XCTAssertEqual(FootprintPreferences.restored(from: nil), FootprintPreferences())
        let encoded = try JSONEncoder().encode(settings)
        XCTAssertEqual(FootprintPreferences.restored(from: encoded), settings)
        let fallback = FootprintPreferences(mode: .manual)
        XCTAssertEqual(FootprintPreferences.restored(from: Data(encoded.prefix(3))), fallback)
        for (start, end, radius, gap) in [(Int.max,24,800,45), (0,Int.min,800,45), (5,5,800,45),
                                          (9,21,2_001,45), (9,21,800,-1)] {
            var bad = settings
            bad.monitorVisits = true
            bad.since = now
            bad.startHour = start
            bad.endHour = end
            bad.radius = radius
            bad.freeMinutes = gap
            XCTAssertEqual(FootprintPreferences.restored(from: try JSONEncoder().encode(bad)), fallback)
        }
    }

    func testMissingConsentCannotReenableResultFeedOrVisitsAfterRestart() throws {
        var saved = settings
        saved.monitorVisits = true
        saved.researchBinding = nil
        let restored = FootprintPreferences.restored(from: try JSONEncoder().encode(saved))
        XCTAssertFalse(restored.monitorVisits)
        XCTAssertFalse(restored.researchAdvice)
        XCTAssertNil(restored.activeAt)
        XCTAssertTrue(restored.nearbyAdvice)
    }
    func testAdviceMatrixWithIndependentExpectedIDs() {
        let closest = item("小面馆", meters: 220)
        let second = item("甜品店", meters: 650)
        var muted = item("别再推荐", meters: 55)
        muted.muted = true
        let all = [SpotSummary(spot: item("已经去过", meters: 15), visits: 1), SpotSummary(spot: muted),
                   SpotSummary(spot: second), SpotSummary(spot: closest),
                   SpotSummary(spot: item("可能超出范围", meters: 798)), SpotSummary(spot: item("太远", meters: 2000))]
        var off = settings
        off.nearbyAdvice = false
        var quiet = settings
        let h = cal.component(.hour, from: now)
        if h == 0 { quiet.startHour = 1 } else { quiet.endHour = h }
        let imminent = AgendaItem(title: "会议", date: now.addingTimeInterval(600), channel: .list, calendar: cal)
        var paused = imminent
        paused.paused = true
        let inProgress = AgendaItem(title: "刚开始", date: now.addingTimeInterval(-120), calendar: cal)
        let later = AgendaItem(title: "晚些时候", date: now.addingTimeInterval(3600), calendar: cal)
        let repeatDaily = AgendaItem(title: "晨会", date: now.addingTimeInterval(-86400 + 1800), rule: .daily, calendar: cal)
        let good = [closest.id, second.id]
        let scenarios: [(String, FootprintPreferences, Bool, LocationSample?, [AgendaItem]?, Set<UUID>, [UUID])] = [
            ("normal", settings, true, fix, [], [], good),
            ("permission revoked", settings, false, fix, [], [], []),
            ("disabled", off, true, fix, [], [], []),
            ("outside hours", quiet, true, fix, [], [], []),
            ("no reading", settings, true, nil, [], [], []),
            ("old", settings, true, .init(point: here, accuracy: 10, date: now.addingTimeInterval(-121)), [], [], []),
            ("future", settings, true, .init(point: here, accuracy: 10, date: now.addingTimeInterval(10)), [], [], []),
            ("inaccurate", settings, true, .init(point: here, accuracy: 301, date: now), [], [], []),
            ("meeting", settings, true, fix, [imminent], [], []),
            ("started", settings, true, fix, [inProgress], [], []),
            ("recurring", settings, true, fix, [repeatDaily], [], []),
            ("paused meeting", settings, true, fix, [paused], [], good),
            ("later", settings, true, fix, [later], [], good),
            ("error reading agenda", settings, true, fix, nil, [], []),
            ("possibly incomplete agenda", settings, true, fix, Array(repeating: later, count: 1_000), [], []),
            ("skipped", settings, true, fix, [], [closest.id], [second.id]),
            ("all skipped", settings, true, fix, [], Set(good), [])
        ]
        for (label, prefs, allowed, reading, entries, skipped, expected) in scenarios {
            let result = AdvisorPolicy.nearby(settings: prefs, now: now, approved: allowed, sample: reading,
                entries: entries, spots: all, recentlySkipped: skipped, calendar: cal)
            XCTAssertEqual(result.map(\.place.id), expected, label)
        }
    }

    func testConcurrentClaimsAndRelaunchRespectDailyLimit() async throws {
        let db = database()
        let start = cal.startOfDay(for: now)
        let date = now
        let total = try await withThrowingTaskGroup(of: Bool.self) { group in
            for _ in 0..<50 {
                group.addTask { try await db.claimReminder(AdvisorPolicy.dailyKey, since: start, now: date) }
            }
            var successes = 0
            for try await result in group where result { successes += 1 }
            return successes
        }
        XCTAssertEqual(total, 1)
        await db.close()
        let again = try await db.claimReminder(AdvisorPolicy.dailyKey, since: start, now: now.addingTimeInterval(60))
        XCTAssertFalse(again)
        let tomorrow = try await db.claimReminder(AdvisorPolicy.dailyKey, since: start.addingTimeInterval(86_400),
                                                  now: now.addingTimeInterval(86_400))
        XCTAssertTrue(tomorrow)
    }

    func testStalePlaceOrNewVisitRecheckedAtDisplay() async throws {
        let db = database()
        let a = try await db.saveSpot(item("想去", meters: 120))
        let older = NearbyIdea(place: a, meters: 120, observedAt: now)
        let first = try await db.nextNearby([older], now: now, calendar: cal)
        XCTAssertEqual(first?.place.id, a.id)
        try await db.saveNote(TravelNote(spotID: a.id, date: now))
        let afterVisit = try await db.nextNearby([older], now: now, calendar: cal)
        XCTAssertNil(afterVisit)
        try await db.remove(spot: a)
        let afterDeletion = try await db.nextNearby([older], now: now, calendar: cal)
        XCTAssertNil(afterDeletion)
    }

    func testIgnoredVenueCoolsDownWithoutBlockingAnother() async throws {
        let db = database()
        let a = try await db.saveSpot(item("A", meters: 20))
        let b = try await db.saveSpot(item("B", meters: 60))
        let ideas = [NearbyIdea(place: a, meters: 20, observedAt: now), NearbyIdea(place: b, meters: 60, observedAt: now)]
        _ = try await db.claimReminder(ideas[0].id, since: .distantPast, now: now)
        let afterOneDay = try await db.nextNearby(ideas, now: now.addingTimeInterval(86400), calendar: cal)
        let afterEight = try await db.nextNearby(ideas, now: now.addingTimeInterval(8 * 86400), calendar: cal)
        XCTAssertEqual(afterOneDay?.place.id, b.id)
        XCTAssertEqual(afterEight?.place.id, a.id)
    }

    private func notice(_ id: String, importance: Int = 1, delay: Int64 = 300, life: Int64 = 8000) -> ResearchNotice {
        let ms = Int64(now.timeIntervalSince1970) * 1000
        return ResearchNotice(id: id, title: "旅行计划", priority: importance, step: 1, finished_ms: ms-delay*1000,
                              expires_ms: ms+life*1000)
    }
    func testResearchOnlyWhenAuthorizedAndStillBound() {
        let candidates = [notice("newest",delay: 20), notice("old",delay: 3700), notice("expired", life: 0),
                          notice("future",delay: -1), notice("priority",importance: 2),notice("wrong/path")]
        for binding in [nil,"another","paired"] as [String?] {
            let list = AdvisorPolicy.research(candidates, settings: settings, binding: binding, now: now, entries: [], calendar: cal)
            XCTAssertEqual(list.map(\.id), binding == "paired" ? ["priority","newest"] : [])
        }
        let disabled = AdvisorPolicy.research(candidates, settings: FootprintPreferences(), binding: "paired",
                                              now: now, entries: [], calendar: cal)
        XCTAssertTrue(disabled.isEmpty)
    }
    func testReadResultsDoNotRepeatAndChangedGoalIsRejected() async throws {
        let db = database()
        let preview = notice("ready")
        let goal: StewardGoal = try JSONDecoder().decode(StewardGoal.self, from: Data("""
        {"id":"ready","title":"旅行计划","method":"web","state":"done","version":4,"completed":1,
        "priority":1,"attempts":1,"automatic":false,"expires_ms":\(preview.expires_ms),"updated_ms":\(preview.finished_ms),
        "steps":[{"number":1,"state":"done","attempts":1,"question":"有哪些景点","result":"已整理",
        "finished_ms":\(preview.finished_ms)}]}
        """.utf8))
        XCTAssertTrue(preview.matches(goal))
        XCTAssertFalse(notice("ready",delay: 299).matches(goal))
        try await db.noteViewed(goal, binding: "a", now: now)
        await db.close()
        let read = try await db.nextResult([preview], binding: "a")
        let independent = try await db.nextResult([preview], binding: "b")
        XCTAssertNil(read)
        XCTAssertEqual(independent?.id, "ready")
    }
}
