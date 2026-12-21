import XCTest
@testable import PhoneAssistant

@MainActor
final class SavedTrailQueryTests: XCTestCase {
    func testOnlyReadOnlyOptedInQuestionsCanAnswerImmediately() throws {
        var buffer = WakeWindow()
        let ask = try XCTUnwrap(buffer.receive("环境声音。小管家，请帮我看看杭州收藏了哪些吃的？"))
        XCTAssertNil(SavedTrailQuery.spoken(ask, enabled: false))
        XCTAssertEqual(SavedTrailQuery.spoken(ask, enabled: true), .places(TrailFilter(city: "杭州", kind: .food)))
        XCTAssertEqual(SavedTrailQuery.spoken("我去过几座城市", enabled: true), .cities)
        for prompt in ["我收藏的咖啡店附近有哪些吃的", "我在杭州收藏的店有几家，发给别人", "删除我在杭州收藏的店",
                       "收藏这里", "联网查我收藏了哪些吃的", "我想去的店有哪些现在营业", "打开地图", "分享我去过哪些城市",
                       "打卡杭州", "我现在的位置", "地图搜索杭州有哪些餐馆", "我有哪些收藏的照片",
                       "把我收藏的店同步到电脑", "查记忆 我去过哪些城市", "给我提醒一下我在杭州收藏的店有几家"] {
            XCTAssertNil(SavedTrailQuery.spoken(prompt, enabled: true), prompt)
        }
        XCTAssertEqual(TrailIntent.parse("小管家，请帮我收藏这里。"), .show(.newHere("")))
        for prompt in ["请把我现在的地址告诉他", "我要打卡重庆", "请帮我打卡杭州", "发送我的 GPS"] {
            guard case .clarify = TrailIntent.parse(prompt) else { return XCTFail(prompt) }
        }
    }

    func testReadBackOnlyThreeMatchingNamesAndNoPrivateDetails() {
        var view = TrailSnapshot()
        for name in ["茶室", "烘焙房", "西湖面馆", "米粉店", "不符合地区"] {
            view.spots.append(SpotSummary(spot: SavedSpot(name: name, point: .init(30,120),
                city: TrailCity(name == "不符合地区" ? "宁波" : "杭州"), address: "不朗读街道",
                kind: .food, tags: ["不朗读的标签"])))
        }
        let query = TrailFilter(city: "杭州", kind: .food)
        let result = SavedTrailQuery.places(query).answer(in: view)
        XCTAssertEqual(result.trail, .map(query))
        XCTAssertEqual(result.text, "杭州 · 美食，有 4 个收藏地点，茶室、烘焙房、西湖面馆等。")
        XCTAssertTrue(result.allowAutomaticRead)
        XCTAssertEqual(SavedTrailQuery.cities.answer(in: view).text, "还没有点亮过城市。")
        let none = SavedTrailQuery.places(TrailFilter(kind: .sight)).answer(in: view)
        XCTAssertEqual(none.text, "景点，没有找到匹配的收藏。")
    }

    func testStaleReadDoesNotReplaceNewerQuestionOrSpeakAfterRevocation() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = FootprintStore(root: root)
        let model = DayModel()
        try await store.saveNote(TravelNote(city: TrailCity("杭州市"), point: GeoPoint(30,120), origin: .manual))
        await model.lookupTrail(.cities, store: store) { false }
        XCTAssertNil(model.reply)
        await model.lookupTrail(.cities, store: store) { true }
        XCTAssertEqual(model.reply?.text, "你点亮了 1 座城市，杭州。")
        XCTAssertEqual(model.reply?.trail, .savedCities)
        await store.close()
    }
}
