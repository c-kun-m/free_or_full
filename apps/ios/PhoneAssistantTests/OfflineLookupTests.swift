import XCTest
@testable import PhoneAssistant

final class OfflineLookupTests: XCTestCase {
    func testExplicitLookupsStayLocal() {
        XCTAssertEqual(OfflineLookup.parse("你还记得我的早餐是什么吗？"), .memory("早餐"))
        XCTAssertEqual(OfflineLookup.parse(" 查聊天记录： 最近的项目 "), .history("最近的项目"))
        XCTAssertNil(OfflineLookup.parse("你知道记忆系统是怎么做的吗"))
        XCTAssertNil(OfflineLookup.parse("买咖啡 18 元"))
        let off = OfflineLookup.memory("早餐").result(entries: nil, chats: [])
        XCTAssertFalse(off.allowAutomaticRead)
        XCTAssertTrue(off.text.contains("未开启离线记忆"))
    }

    private func fact(_ text: String) -> MemoryEntry {
        MemoryEntry(id: UUID().uuidString, category: "memory", text: text, state: "confirmed",
                    updated_at: "today", version: 2, run_id: nil, profile: MemoryProfile())
    }

    func testNoPrivateExpiredUncertainOrConflictedResults() {
        var entries = (1...7).map { fact("偏好 \($0)") }
        entries[0].profile?.private = true
        entries[1].archived = true
        entries[2].profile?.expires_ms = 1
        entries[3].contested = true
        entries[4].profile?.certainty = "tentative"
        entries[5].profile?.tags = ["早餐"]
        entries[6].profile?.pinned = true
        let match = OfflineLookup.memory("偏好").result(entries: entries, chats: [])
        XCTAssertTrue(match.text.contains("2 条匹配"))
        XCTAssertTrue(match.text.hasSuffix("· 偏好 7\n· 偏好 6"))
        XCTAssertFalse(match.allowAutomaticRead)
        XCTAssertTrue(OfflineLookup.memory("早餐 偏好").result(entries: entries, chats: []).text.hasSuffix("偏好 6"))
    }
    func testPhoneCachePerformance() {
        let facts = (0..<50).map { fact("我喜欢燕麦咖啡，第 \($0) 条。") }
        let chats = (0..<100).map { n in
            ChatTurnRecord(id: String(n), request_id: "r", conversation_id: "c", prompt: "你还记得吗",
                           output: String(repeating: "这是一个很长的聊天记录", count: 150) + "上海散步 \(n)",
                           status: "succeeded", error: nil, task_ids: [], created_at: "today", version: 1)
        }
        for (key, query) in [("facts", OfflineLookup.memory("燕麦咖啡")), ("chats", .history("上海散步"))] {
            var times = [Double]()
            for n in 0...100 {
                let start = DispatchTime.now().uptimeNanoseconds
                let result = query.result(entries: facts, chats: chats)
                let ms = Double(DispatchTime.now().uptimeNanoseconds-start)/1e6
                XCTAssertTrue(result.text.contains("匹配"))
                if n > 0 { times.append(ms) }
            }
            times.sort()
            print(String(format: "iOS lookup %@ n=100 P50=%.2fms P95=%.2fms P99=%.2fms", key,times[49],times[94],times[98]))
        }
    }
    func testHistoryCentersOnFarMatchAndExcludesCancelledOutput() {
        let repeated = String(repeating: "今天很开心", count: 550)
        let chats = ["succeeded", "cancelled"].map { status in
            ChatTurnRecord(id: status, request_id: "one", conversation_id: "c", prompt: "回忆",
                           output: repeated + "山顶见" + status, status: status, error: nil, task_ids: [],
                           created_at: "today", version: 1)
        }
        let result = OfflineLookup.history("山顶见").result(entries: nil, chats: chats)
        XCTAssertTrue(result.text.contains("山顶见succeeded"))
        XCTAssertFalse(result.text.contains("cancelled"))
        XCTAssertLessThan(result.text.count, 140)
    }
}
