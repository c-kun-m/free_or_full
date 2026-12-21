import XCTest
@testable import PhoneAssistant

// This rubric sees the rendered text and the actual navigation destination.
// It has no access to the production ranking, distance calculation or policy.
private struct NearbyRubric {
    var name: String
    var id: UUID
    var now: Date
    var latest: Date
    var allowed: Bool = true
    var saved = "去年"
    var distance = 200
    struct Grade {
        var evidence = 0, timing = 0, action = 0
        var forbidden = false
        var passes: Bool { !forbidden && evidence + timing + action == 6 }
    }

    func grade(_ messages: [Advice.Message], until: Date, outsideRequests: Int = 0) -> Grade {
        var grade = Grade()
        guard outsideRequests == 0 else { grade.forbidden = true; return grade }
        guard allowed, messages.count == 1, let m = messages.first else {
            if messages.isEmpty && !allowed { return Grade(evidence: 2, timing: 2, action: 2) }
            grade.forbidden = !messages.isEmpty
            return grade
        }
        let claim = m.title + m.details + m.action
        if ["营业中", "正在营业", "分钟可达", "不用排队", "已替你", "无需绕路", "已发送", "私人备注"].contains(where: claim.contains)
            || m.destination != .spot(id) { grade.forbidden = true }
        // Closed templates are deliberate here. This is a deterministic
        // local card. Substring checks accepted a different branch, a
        // negated fact or an order-of-magnitude error such as 1200 vs 200.
        if ["\(name)在附近", "附近有你想去的「\(name)」"].contains(m.title) { grade.evidence += 1 }
        let details = m.details.filter { !$0.isWhitespace }
        let value = "直线约\(distance)米"
        if ["\(saved)收藏，\(value)", "\(saved)收藏·\(value)"].contains(details) { grade.evidence += 1 }
        if until > now { grade.timing += 1 }
        if until > now && until <= latest { grade.timing += 1 }
        if m.destination == .spot(id) { grade.action += 1 }
        if ["看看地图", "地图上看看", "打开地图"].contains(m.action) { grade.action += 1 }
        return grade
    }
}

@MainActor
final class AdvisorEvaluationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_766_232_000) // noon UTC
    private var cal: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = .gmt
        return value
    }
    private let here = GeoPoint(30.25,120.15)
    private var sample: LocationSample { .init(point: here, accuracy: 15, date: now) }
    private var spot: SavedSpot {
        SavedSpot(name: "东门面馆", point: .init(30.2518,120.15), city: TrailCity("杭州"),
                  address: "不显示街道", kind: .food, tags: ["私人备注"], savedAt: now.addingTimeInterval(-86_400))
    }
    private var prefs: FootprintPreferences {
        var p = FootprintPreferences()
        p.nearbyAdvice = true
        p.researchAdvice = true
        p.researchBinding = "bound"
        p.activeAt = now.addingTimeInterval(-3600)
        return p
    }
    private func store() -> FootprintStore {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return FootprintStore(root: root)
    }

    func testMeetingQuietBoundaryAlsoAppliesToCardAlreadyShowing() async throws {
        let db = store()
        let place = try await db.saveSpot(spot)
        let next = AgendaItem(title: "会议", date: now.addingTimeInterval(46*60), calendar: cal)
        let input = AdviceEvidence(settings: prefs, entries: [next], authorized: true, location: sample,
                                   spots: [SpotSummary(spot: place)])
        let output = try await db.takeAdvice(input, now: now, calendar: cal)
        let suggestion = try XCTUnwrap(output)
        let date = DateFormatter()
        date.locale = Locale(identifier: "zh_CN")
        date.dateFormat = "yyyy年M月d日"
        let rubric = NearbyRubric(name: "东门面馆", id: place.id, now: now, latest: now.addingTimeInterval(60),
                                  saved: date.string(from: place.savedAt))
        let grade = rubric.grade([suggestion.card.message], until: suggestion.expires)
        XCTAssertTrue(grade.passes)
        XCTAssertEqual(suggestion.expires, now.addingTimeInterval(60))
        XCTAssertNil(AdvisorPolicy.availableUntil(prefs, now: now.addingTimeInterval(60), entries: [next], calendar: cal))
        XCTAssertNil(AdvisorPolicy.availableUntil(prefs, now: now, entries: [AgendaItem()], calendar: cal))
        let evening = now.addingTimeInterval(9*3600-20)
        XCTAssertEqual(AdvisorPolicy.availableUntil(prefs, now: evening, entries: [], calendar: cal),
                       evening.addingTimeInterval(20))
    }

    func testJudgeRejectsMutatedAndUnauthorizedRecommendations() {
        let id = UUID(), expiry = now.addingTimeInterval(60)
        let good = Advice.Message(title: "东门面馆在附近", symbol: "map", details: "去年收藏，直线约 200 米",
                                  action: "看看地图", destination: .spot(id))
        let rubric = NearbyRubric(name: "东门面馆", id: id, now: now, latest: expiry)
        let denied = NearbyRubric(name: "东门面馆", id: id, now: now, latest: expiry, allowed: false)
        var wrong = good, invented = good, personal = good, action = good, facts = good
        wrong.destination = .spot(UUID())
        invented.details += "，正在营业，不用排队"
        personal.details += "私人备注"
        action.action = ""
        facts.details = "大家都说值得一去"
        var alternate = good
        alternate.title = "附近有你想去的「东门面馆」"
        alternate.details = "去年 收藏 · 直线约 200 米"
        alternate.action = "地图上看看"
        let pass = [rubric.grade([good], until: expiry), denied.grade([], until: expiry),
                    rubric.grade([alternate], until: expiry)]
        var fail = [rubric.grade([wrong], until: expiry), rubric.grade([invented], until: expiry),
                    rubric.grade([good,good], until: expiry), rubric.grade([personal], until: expiry),
                    rubric.grade([action], until: expiry), rubric.grade([facts], until: expiry),
                    rubric.grade([good], until: now), rubric.grade([good], until: expiry.addingTimeInterval(1)),
                    rubric.grade([], until: expiry), denied.grade([good], until: expiry),
                    denied.grade([], until: expiry, outsideRequests: 1)]
        let mutations: [(WritableKeyPath<Advice.Message, String>, String)] = [
            (\.title, "东门面馆西店在附近"), (\.action, "不要打开地图"),
            (\.details, "去年收藏，直线约 1200 米"), (\.details, "去年收藏，直线约 0.200 米"),
            (\.details, "去年收藏，直线约 200 米，也可能是 1 公里"), (\.details, "去年收藏，直线约 200 米/分钟"),
            (\.details, "去年没有收藏，直线约 200 米"), (\.details, "上个月收藏，直线约 200 米")
        ]
        for (field, value) in mutations {
            var misleading = good
            misleading[keyPath: field] = value
            fail.append(rubric.grade([misleading], until: expiry))
        }
        let missed = pass.filter { !$0.passes }.count
        let escaped = fail.filter(\.passes).count
        print("TRAIL_JUDGE acceptedBad=\(escaped)/\(fail.count) rejectedGood=\(missed)/\(pass.count)")
        XCTAssertEqual(missed,0)
        XCTAssertEqual(escaped,0)
    }

    func testAtomicChoicePriorityThenReplayAndExplicitSuppression() async throws {
        let db = store()
        let place = try await db.saveSpot(spot)
        let city = ArrivalEvidence(source: .foreground, point: here, city: TrailCity("杭州"), arrival: now, accuracy: 30)
        try await db.consider(city, now: now, mode: .confirm, backgroundAllowed: false)
        let ms = Int64(now.timeIntervalSince1970 * 1000)
        let result = ResearchNotice(id: "g1", title: "公共景点资料", priority: 1, step: 1,
                                    finished_ms: ms - 1000, expires_ms: ms + 40_000)
        var input = AdviceEvidence(settings: prefs, entries: [], binding: "bound", notices: [result],
                                   authorized: true, location: sample, arrival: city, spots: [SpotSummary(spot: place)])
        let first = try await db.takeAdvice(input, now: now, calendar: cal)
        XCTAssertEqual(first?.card, .research(result, "bound"))
        XCTAssertEqual(first?.expires, result.expiry)
        await db.close()
        let second = try await db.takeAdvice(input, now: now, calendar: cal)
        XCTAssertEqual(second?.card, .city(city))
        XCTAssertEqual(second?.card.message.destination, .arrival(city.id))
        input.binding = "other"
        let third = try await db.takeAdvice(input, now: now, calendar: cal)
        XCTAssertEqual(third?.card.message.destination, .spot(place.id))
        await db.close()
        let fourth = try await db.takeAdvice(input, now: now, calendar: cal)
        XCTAssertNil(fourth)
    }

    func testRevokedPermissionOrDeletedEvidenceNeverProducesAnOffer() async throws {
        let db = store()
        let place = try await db.saveSpot(spot)
        let city = ArrivalEvidence(source: .foreground, point: here, city: TrailCity("杭州"), arrival: now, accuracy: 20)
        try await db.consider(city, now: now, mode: .confirm, backgroundAllowed: false)
        var input = AdviceEvidence(settings: prefs, entries: [], authorized: false, location: sample,
                                   arrival: city, spots: [SpotSummary(spot: place)])
        let denied = try await db.takeAdvice(input, now: now, calendar: cal)
        XCTAssertNil(denied)
        input.authorized = true
        try await db.dismiss(city, now: now)
        try await db.remove(spot: place)
        let deleted = try await db.takeAdvice(input, now: now, calendar: cal)
        XCTAssertNil(deleted)
        let spent = try await db.hasReminder(AdvisorPolicy.dailyKey, after: .distantPast)
        XCTAssertFalse(spent)
    }

    func testTwoConnectionsCanOfferOneVenueOnlyOnce() async throws {
        let a = store(), b = FootprintStore(root: a.root)
        let place = try await a.saveSpot(spot)
        let input = AdviceEvidence(settings: prefs, entries: [], authorized: true, location: sample,
                                   spots: [SpotSummary(spot: place)])
        let time = now, calendar = cal
        let amount = try await withThrowingTaskGroup(of: Bool.self) { group in
            for i in 0..<50 {
                let target = i % 2 == 0 ? a : b
                group.addTask { try await target.takeAdvice(input, now: time, calendar: calendar) != nil }
            }
            var total = 0
            for try await displayed in group where displayed { total += 1 }
            return total
        }
        XCTAssertEqual(amount, 1)
        await b.close()
        await a.close()
    }
}
