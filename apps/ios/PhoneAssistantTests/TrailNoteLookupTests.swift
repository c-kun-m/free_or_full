import XCTest
@testable import PhoneAssistant

@MainActor
final class TrailNoteLookupTests: XCTestCase {
    private let point = GeoPoint(30.25, 120.15)
    private func database() -> FootprintStore {
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return FootprintStore(root: url)
    }

    func testPrefilterAgreesWithFullLiteralSearch() throws {
        func original(_ s: String) -> String {
            s.folding(options: [.diacriticInsensitive, .widthInsensitive, .caseInsensitive],
                      locale: Locale(identifier: "zh_CN"))
                .components(separatedBy: .whitespacesAndNewlines).joined()
        }
        let inputs = ["", "下次 坐\t窗边", "Café\n５Ｆ 和 🌇", "A\u{200B}B", "e\u{301}\u{200D}x", "𠀀　A\r\nB",
                      "9\u{FE0F}\u{20E3}", "３ ４\u{301}５", "窗\u{FE0F}　边", "豈", "①②３", "50%_折扣"]
        var samples = inputs
        let atoms = ["窗", "边", "９", "9", "\u{301}", "\u{FE0F}", "\u{200B}", "\u{200D}",
                     " ", "　", "\t", "\n", "Ｃ", "○", "🍐", "é", "5", "ﬁ", "豈", "豈"]
        for a in atoms {
            for b in atoms {
                samples.append(a + b + " 座" + a)
                samples.append("A" + a + b + "\n9")
            }
        }
        for phrase in ["窗", "边", "窗边", "Café5", "9", "９", "９９", "折扣", "5", "豈", "豈", "座 9",
                       "A9", "é", "e", "c", "ﬁ", "%_", "9\u{FE0F}\u{20E3}", "🍐", "𠀀"] {
            let matcher = try XCTUnwrap(TrailNoteMatcher(phrase))
            let key = original(phrase)
            for (i, text) in samples.enumerated() {
                XCTAssertEqual(matcher.matches(text), original(text).contains(key), "\(phrase) row \(i)")
            }
        }
        XCTAssertNil(TrailNoteMatcher("\t\u{200B}\n"))
    }

    func testOnlyExplicitCollectionSearchStaysLocalWithNoWakePlayback() {
        let prompts = [
            "请在收藏里搜「下次坐窗边」", "搜索我的收藏，下次坐窗边。", "小管家，查收藏笔记 下次坐窗边",
            "收藏里搜下次坐窗边", "在我的收藏里搜索：下次坐窗边", "搜收藏笔记 “下次坐窗边”"
        ]
        for phrase in prompts {
            XCTAssertEqual(TrailIntent.parse(phrase), .show(.map(TrailFilter(term: "下次坐窗边"))))
            XCTAssertNil(SavedTrailQuery.spoken(phrase, enabled: true))
        }
        XCTAssertNil(SavedTrailQuery.spoken("搜收藏有哪些小吃", enabled: true))
        XCTAssertEqual(TrailIntent.parse("搜收藏 Blue Key"), .show(.map(TrailFilter(term: "Blue Key"))))
        for phrase in ["查收藏笔记", "把我的收藏笔记发给其他人", "在收藏里搜，并删除所有笔记",
                       "搜收藏" + String(repeating: "大", count: 121)] {
            guard case .clarify = TrailIntent.parse(phrase) else { return XCTFail(phrase) }
        }
        XCTAssertNil(TrailIntent.parse("找一篇关于宋代收藏文化的论文"))
    }

    func testLiteralMatchesAreDeduplicatedAndRespectFiltersAndEdits() async throws {
        let db = database()
        let first = try await db.saveSpot(SavedSpot(name: "茶坊", point: point, city: TrailCity("杭州"), kind: .coffee))
        let other = try await db.saveSpot(SavedSpot(name: "小菜馆", point: point, city: TrailCity("绍兴"), kind: .food))
        var note = try await db.saveNote(TravelNote(spotID: first.id, visited: false, text: "下次坐窗边。 Café ５Ｆ"))
        let newer = try await db.saveNote(TravelNote(spotID: first.id, visited: false, text: "窗边 50%_折扣。"))
        try await db.saveNote(TravelNote(spotID: other.id, text: "窗边 50X。"))
        try await db.saveNote(TravelNote(text: "窗边住一晚", city: TrailCity("杭州"), point: point, origin: .manual))
        await db.close()
        let spots = try await db.snapshot()
        let query = try XCTUnwrap(TrailNoteLookup("窗 边", in: spots, active: true))
        let result = try await query.execute(in: db)
        XCTAssertEqual(result.spots, [first.id, other.id])
        let filter = TrailFilter(city: "杭州", status: .wish, term: query.phrase)
        XCTAssertEqual(filter.apply(spots.spots, fix: nil, now: Date(), notes: result.spots).map(\.id), [first.id])
        let folded = try await db.placesWithNote(containing: "cafe 5f")
        XCTAssertEqual(folded, [first.id])
        let literal = try await db.placesWithNote(containing: "%_")
        XCTAssertEqual(literal, [first.id])
        let empty = try await db.placesWithNote(containing: " ")
        XCTAssertTrue(empty.isEmpty)
        note.text = "改坐花园"
        try await db.saveNote(note)
        try await db.remove(note: newer)
        let refreshed = try await db.snapshot()
        XCTAssertNotEqual(query, TrailNoteLookup(query.phrase, in: refreshed, active: true))
        XCTAssertNil(TrailNoteLookup(query.phrase, in: refreshed, active: false))
        XCTAssertNil(TrailNoteLookup("", in: refreshed, active: true))
        let updated = try await db.placesWithNote(containing: "窗边")
        XCTAssertEqual(updated, [other.id])
        try await db.remove(spot: other)
        let last = try await db.placesWithNote(containing: "窗边")
        XCTAssertTrue(last.isEmpty)
    }

    func testCancelledAndInvalidInputCannotReturnStaleHits() async throws {
        let db = database()
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await db.placesWithNote(containing: "文字")
        }
        do { _ = try await cancelled.value; XCTFail() } catch is CancellationError {}
        for term in ["\0", String(repeating: "X", count: 121)] {
            do { _ = try await db.placesWithNote(containing: term); XCTFail() }
            catch { XCTAssertEqual(error as? TrailError, .invalid) }
        }
    }
}
