import XCTest
@testable import PhoneAssistant

@MainActor
final class VisitHistoryQueryTests: XCTestCase {
    private let point = GeoPoint(30.22,120.12)
    private let city = TrailCity("杭州市")

    func testAnchoredQueriesAndPrivateHandsFreeGate() {
        let cases: [(String,String,VisitHistoryQuery.Detail)] = [
            ("我上次去杭州是哪天？", "杭州", .last),
            ("小管家，帮我查一下我最近一次去杭州是什么时候。", "杭州", .last),
            ("我第一次去和平饭店是哪一天", "和平饭店", .first),
            ("我首次到访宁波是几月几号", "宁波", .first),
            ("我第一次是什么时候去的杭州", "杭州", .first),
            ("我上次什么时候到访的上海", "上海", .last),
            ("我去过几次上海", "上海", .count),
            ("我去过杭州市多少次", "杭州市", .count),
            ("去了几次 Café ７", "cafe7", .count)
        ]
        for (input,name,detail) in cases {
            let expected = VisitHistoryQuery(name: name, detail: detail)
            XCTAssertEqual(TrailIntent.parse(input), .history(expected), input)
            XCTAssertNil(SavedTrailQuery.spoken(input, enabled: false))
            XCTAssertEqual(SavedTrailQuery.spoken(input, enabled: true), .history(expected), input)
        }
    }

    func testCompositeHistoryQuestionsStayLocalAndNeverReadAloudOnWake() {
        for prompt in ["我上次去杭州是哪天，发给朋友", "查记忆，我第一次去杭州是哪天",
                       "我去过杭州几次？同步到电脑", "分享我上次什么时候到访的上海",
                       "提醒我去过几次杭州", "我上次去杭州的照片是什么时候", "我的到访记录导出给 Codex"] {
            guard case .clarify = TrailIntent.parse(prompt) else { XCTFail(prompt); continue }
            XCTAssertNil(SavedTrailQuery.spoken(prompt, enabled: true))
        }
        for prompt in ["第一次去杭州三日游怎么安排", "打卡跳舞", "查记忆 宁波", "明天去上海要带什么",
                       "我去了三次健身房", "我想去和平饭店吃饭，有什么招牌菜"] {
            XCTAssertNil(TrailIntent.parse(prompt), prompt)
        }
    }

    func testOnlyVisitedRowsSupplyDatesAndDeletedVisitsDisappearWithoutNetwork() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = FootprintStore(root: root)
        let place = try await store.saveSpot(SavedSpot(name: "Café ７", point: point, city: city,
                                                       address: "私人地址", kind: .coffee))
        let last = VisitHistoryQuery(name: "cafe7", detail: .last)
        let wish = try await store.answer(.history(last))
        XCTAssertEqual(wish.text, "已收藏「Café ７」，还没有到访记录。")
        let recent = Date().addingTimeInterval(-5 * 86400)
        let oldest = recent.addingTimeInterval(-7 * 86400)
        try await store.saveNote(TravelNote(spotID: place.id, date: Date(), visited: false, text: "私人备注"))
        let visitB = try await store.saveNote(TravelNote(spotID: place.id, date: recent, text: "私人到访"))
        try await store.saveNote(TravelNote(spotID: place.id, date: oldest))
        await store.close()
        let newest = try await store.answer(.history(last))
        XCTAssertEqual(newest.text, "「Café ７」最近的到访记录是 \(recent.travelDate())。")
        XCTAssertEqual(newest.trail, .spot(place.id))
        let first = try await store.answer(.history(.init(name: "cafe7", detail: .first)))
        XCTAssertEqual(first.text, "「Café ７」最早的到访记录是 \(oldest.travelDate())。")
        let count = try await store.answer(.history(.init(name: "杭州", detail: .count)))
        XCTAssertEqual(count.text, "「杭州」有 2 条到访记录。")
        XCTAssertEqual(count.trail, .city(city.id))
        try await store.remove(note: visitB)
        let updated = try await store.answer(.history(last))
        XCTAssertTrue(updated.text.contains(oldest.travelDate()))
        let cityLast = try await store.answer(.history(.init(name: "杭州市", detail: .last)))
        XCTAssertTrue(cityLast.text.contains(oldest.travelDate()))
        XCTAssertEqual(cityLast.trail, .city(city.id))
        await store.close()
    }

    func testNeverMergeBranchesOrGuessByPartialName() {
        let now = Date()
        let records = ["分店一", "分店二"].map { address in
            SpotSummary(spot: SavedSpot(name: "山景面馆", point: point, address: address),
                        visits: 1, earliest: now, latest: now)
        }
        let data = TrailSnapshot(spots: records)
        let conflict = VisitHistoryQuery(name: "山景面馆", detail: .count).answer(in: data)
        XCTAssertTrue(conflict.text.contains("多个同名"))
        XCTAssertFalse(conflict.text.contains("分店"))
        XCTAssertEqual(conflict.trail, .map(TrailFilter(term: "山景面馆")))
        let absent = VisitHistoryQuery(name: "山景", detail: .last).answer(in: data)
        XCTAssertTrue(absent.text.contains("没找到"))
        XCTAssertFalse(absent.text.contains("从未去过"))
    }
}
