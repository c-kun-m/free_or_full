import XCTest
import MapKit
@testable import PhoneAssistant

@MainActor
final class TrailQueryTests: XCTestCase {
    func testVoiceAndKeyboardExamples() {
        let expected: [(String, FootprintRequest)] = [
            ("打开足迹地图", .map()),
            ("打开我的杭州足迹地图。", .map(TrailFilter(city: "杭州"))),
            ("点亮当前城市", .checkIn),
            ("帮我点亮这座城市", .checkIn),
            ("收藏一下我现在的位置", .newHere("")),
            ("收藏这里", .newHere("")),
            ("帮我记住这家咖啡店，环境很安静。", .newHere("环境很安静")),
            ("小管家，收藏一下这里。", .newHere("")),
            ("我在杭州收藏了哪些吃的？", .map(TrailFilter(city: "杭州", kind: .food))),
            ("我之前在上海收藏过哪些好吃的店？", .map(TrailFilter(city: "上海", kind: .food))),
            ("看看附近有没有我以前收藏过的地方。", .map(TrailFilter(nearby: true))),
            ("附近收藏的咖啡店", .map(TrailFilter(kind: .coffee, nearby: true))),
            ("上海收藏的想去的咖啡店", .map(TrailFilter(city: "上海", kind: .coffee, status: .wish))),
            ("地图搜索 杭州西湖", .search("杭州西湖")),
            ("我去过哪些城市", .savedCities),
            ("打开我在成都想去的店", .map(TrailFilter(city: "成都", status: .wish))),
            ("杭州还有哪些没去过的咖啡店", .map(TrailFilter(city: "杭州", kind: .coffee, status: .wish))),
            ("查看北京的足迹", .map(TrailFilter(city: "北京"))),
            ("查看我收藏的地点", .map())
        ]
        for (input, outcome) in expected {
            XCTAssertEqual(TrailIntent.parse(input), .show(outcome), input)
        }
    }

    func testPrivateOrAmbiguousRequestsStayLocal() {
        for text in ["打卡杭州", "打卡上海市", "删除我收藏的所有店铺", "上传我的收藏地点", "这家店的精确坐标和我的位置",
                     "把当前位置发给别人", "昨天我收藏了哪些店铺", "我收藏的店铺现在营业吗", "取消收藏这里",
                     "我在杭州收藏过哪些咖啡店和餐厅", "收藏这里并发给别人",
                     "我今天去了杭州，帮我打卡", "把这个位置分享给朋友", "清空足迹地图", "记录当前经纬度",
                     "收藏当前位置" + String(repeating:"很长",count: 600)] {
            guard case .clarify = TrailIntent.parse(text) else { XCTFail("unclear query: \(text.prefix(30))"); continue }
        }
    }

    func testNoInterferenceWithDiaryBudgetAgendaOrResearch() {
        for input in ["打卡瑜伽", "打卡喝咖啡", "今天阅读半小时", "今天微信花了多少钱", "明天九点提醒我开会",
                      "问一下 Codex，如何生成一份报告", "查记忆 咖啡", "给我解释地图投影", "喝咖啡对睡眠有什么影响",
                      "我想做一个图片收藏软件", "今天记一笔 地铁3元", "记录跑步 3 公里", "杭州明天下雨吗"] {
            XCTAssertNil(TrailIntent.parse(input), input)
        }
        guard case .activity = LocalCommand.parse("打卡瑜伽") else { return XCTFail("activity picker") }
    }

    func testMapFilterExactCityAndNearest() {
        let date = Date()
        let coords = [30.25,30.26,30.24,30.38]
        let rows = coords.enumerated().map { i, lat in
            SpotSummary(spot: SavedSpot(name: "Shop \(i)", point: .init(lat,120),
                         city: TrailCity(i == 2 ? "宁波" : "杭州市"), kind: i == 1 ? .sight : .coffee),
                         visits: i == 0 ? 1 : 0)
        }
        let location = LocationSample(point: .init(30.252,120), accuracy: 10, date: date)
        var f = TrailFilter(city: "杭州",kind: .coffee,status: .wish)
        XCTAssertEqual(f.apply(rows, fix: nil, now: date).map(\.spot.name), ["Shop 3"])
        f = TrailFilter(nearby: true)
        XCTAssertEqual(f.apply(rows, fix: location, now: date).map(\.spot.name), ["Shop 0","Shop 1","Shop 2"])
        XCTAssertTrue(f.apply(rows,fix: nil, now: date).isEmpty)
        XCTAssertTrue(f.apply(rows,fix: location, now: date.addingTimeInterval(200)).isEmpty)
        XCTAssertEqual(TrailFilter(term: "shop0").apply(rows, fix: nil, now: date).count, 1)
    }

    func testMapGroupsAndAntimeridian() {
        let pins = [GeoPoint(10,179.5),GeoPoint(10,-179.4)]
        let overview = MarkerLayout.overview(pins)
        XCTAssertLessThan(overview.span.longitudeDelta, 4)
        XCTAssertTrue(pins.allSatisfy { MarkerLayout.visible($0, region: overview) })
        let here = GeoPoint(30,120)
        let places = (0..<1_000).map { SpotSummary(spot: SavedSpot(name:"Store \($0)", point: here, city: TrailCity("杭州"))) }
        let zoomed = MKCoordinateRegion(center: here.coordinate, latitudinalMeters: 2_000, longitudinalMeters: 2_000)
        let nearby = MarkerLayout.markers(for: places, stamps: [],region: zoomed,useCities: false)
        XCTAssertEqual(nearby.count,1)
        XCTAssertEqual(nearby[0].count, 1_000)
        let far = MarkerLayout.markers(for: places, stamps: [], region: MarkerLayout.overview([]), useCities: true)
        XCTAssertEqual(far.first?.visited,false)
        let mark = CityStamp(city: TrailCity("杭州"), point: here, first: Date(), last: Date(), count: 2)
        let lit = MarkerLayout.markers(for: places, stamps: [mark], region: MarkerLayout.overview([]), useCities: true)
        XCTAssertEqual(lit.first?.visited,true)
        XCTAssertEqual(lit.first?.count,1000)
        XCTAssertTrue(lit[0].caption.contains("1000"))
        XCTAssertTrue(lit[0].accessibilityName.contains("首次到访"))
    }

    func testExactCityFilterDoesNotLeakNamesakeFromAnotherRegion() {
        let north = TrailCity("Springfield", province: "Illinois", country: "US")
        let south = TrailCity("Springfield", province: "Missouri", country: "US")
        let rows = [north, south].map {
            SpotSummary(spot: SavedSpot(name: "Café ７", point: .init(38, -90), city: $0))
        }
        let scoped = TrailFilter(city: north.title, cityID: north.id, term: "cafe7")
        XCTAssertEqual(scoped.apply(rows, fix: nil, now: Date()), [rows[0]])
        XCTAssertEqual(TrailFilter(city: north.title).apply(rows, fix: nil, now: Date()), rows)
    }

    func testForeignLanguageSearchMustResolveCityBeforeSaving() {
        func result(_ city: TrailCity) -> FoundPlace {
            FoundPlace(name: "Leifeng Pagoda", address: "", point: .init(30.24,120.15),
                       city: city, mapID: "place-identity", kind: .sight)
        }
        let external = result(TrailCity("Hangzhou"))
        XCTAssertNil(external.spot.city)
        XCTAssertEqual(external.spot.mapID, external.mapID)
        let domestic = result(TrailCity("杭州市"))
        XCTAssertEqual(domestic.spot.city?.id, TrailCity("杭州").id)
        XCTAssertNil(result(TrailCity("Florence", country: "IT")).cityForEditing)
    }

    func testSmallOverlappingGroupPreservesOnlyItsMembers() throws {
        let one = GeoPoint(30,120), other = GeoPoint(30.003,120.004)
        let rows = [one,one,other].enumerated().map { index, point in
            SpotSummary(spot: SavedSpot(name: "店\(index)", point: point))
        }
        let region = MKCoordinateRegion(center: one.coordinate, latitudinalMeters: 1600, longitudinalMeters: 1600)
        let pins = MarkerLayout.markers(for: rows, stamps: [], region: region, useCities: false)
        XCTAssertEqual(pins.count,2)
        let stacked = try XCTUnwrap(pins.first { $0.count == 2 })
        guard case .cluster(let group) = stacked.target else { return XCTFail("Overlapping stores are unreachable") }
        XCTAssertEqual(Set(group.map(\.id)),Set(rows.prefix(2).map { $0.id.uuidString }))
        XCTAssertEqual(pins.first { $0.count == 1 }?.id,rows.last?.id.uuidString)
    }

    func testLockedInboxIsBoundedAndClearedOnRevocation() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let buffer = VisitBuffer(root: root)
        let now = Date()
        for i in 0..<27 {
            let item = ArrivalEvidence(source: .visit, point: .init(30,120), arrival: now.addingTimeInterval(Double(-i)), accuracy: 50)
            try await buffer.enqueue(item, at: now)
            try await buffer.enqueue(item, at: now)
        }
        let items = try await buffer.load(at: now)
        XCTAssertEqual(items.count,24)
        XCTAssertEqual(items.first?.evidence.arrival.timeIntervalSince(now) ?? 0, -23, accuracy: 0.001)
        XCTAssertEqual(items.last?.evidence.arrival.timeIntervalSince(now) ?? 1, 0, accuracy: 0.001)
        try await buffer.clear()
        let cleared = try await buffer.load()
        XCTAssertTrue(cleared.isEmpty)
    }

    func testDamagedInboxFileDoesNotBlockValidVisitOrEraseOtherFiles() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let buffer = VisitBuffer(root: root)
        let fresh = ArrivalEvidence(source: .visit, point: GeoPoint(30,120), arrival: Date(), accuracy: 80)
        try await buffer.enqueue(fresh)
        let other = root.appending(path: "unrelated.data")
        try Data([17]).write(to: other)
        let oversized = root.appending(path: UUID().uuidString + ".visit")
        try Data(repeating: 0, count: 8_200).write(to: oversized)
        let invalid = root.appending(path: UUID().uuidString + ".visit")
        try Data("oops".utf8).write(to: invalid)
        let loaded = try await buffer.load()
        XCTAssertEqual(loaded.map(\.evidence.id), [fresh.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: oversized.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: invalid.path))
        XCTAssertEqual(try Data(contentsOf: other), Data([17]))
    }

    func testArrivalBufferNeverPersistsNamesOrOldFixes() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let buffer = VisitBuffer(root: root)
        let now = Date()
        let one = ArrivalEvidence(source: .visit, point: .init(30,120), arrival: now, accuracy: 50)
        var named = one
        named.city = TrailCity("杭州")
        try await buffer.enqueue(named, at: now)
        var old = one
        old.arrival = now.addingTimeInterval(-400_000)
        try await buffer.enqueue(old, at: now)
        let none = try await buffer.load()
        XCTAssertTrue(none.isEmpty)
        try await buffer.enqueue(one, at: now)
        let after = try await buffer.load(at: now.addingTimeInterval(400_000))
        XCTAssertTrue(after.isEmpty)
    }
}
