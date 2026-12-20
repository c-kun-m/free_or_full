import XCTest
@testable import PhoneAssistant

// These examples are printed in the app and the handoff guides. Exercise the
// ordering used by the chat composer so an example cannot silently fall
// through to a cloud model when a new intent is added.
final class GuideExamplesTests: XCTestCase {
    private func local(_ text: String) -> LocalCommand? {
        XCTAssertNil(ResearchPrompt.parse(text), text)
        XCTAssertNil(StickerPrompt.parse(text), text)
        XCTAssertNil(OfflineLookup.parse(text), text)
        return LocalCommand.parse(text)
    }

    func testLunchSubwayAndCorrection() {
        for input in ["午饭25元，地铁3块", "午饭 25 元，地铁 3 块"] {
            guard case .expenses(let rows) = local(input) else { XCTFail(input); continue }
            XCTAssertEqual(rows.map(\.fen), [2500, 300])
            XCTAssertEqual(rows.reduce(0) { $0 + $1.fen }, 2800)
        }
        guard case .correct(let change) = local("把午饭改成28") else { return XCTFail() }
        XCTAssertEqual(change.fen, 2800)
        XCTAssertTrue(change.titles.contains("午饭"))
        XCTAssertEqual(local("今天花了多少钱"), .spending(.day, 0))
    }

    func testChannelExamplesDoNotRequirePairingOrAChatRequest() {
        for input in ["用微信支付午饭 25 元", "记账，用微信支付午饭 25 元，微信 地铁 3 元"] {
            guard case .expenses(let rows) = local(input) else { XCTFail(input); continue }
            XCTAssertEqual(rows.map(\.fen), input.contains("地铁") ? [2500, 300] : [2500])
            XCTAssertTrue(rows.allSatisfy { $0.channel == .wechat })
            XCTAssertEqual(rows.first?.title, "午饭")
        }
        XCTAssertEqual(local("今天微信花了多少钱"),
                       .spendingReport(.init(period: .day, offset: 0, channel: .only(.wechat), detail: .category)))
    }

    func testActivityAndScheduleReview() {
        for phrase in ["记录跑步 3.5 公里", "今天阅读半小时", "打卡瑜伽"] {
            guard case .activity = local(phrase) else { XCTFail(phrase); continue }
        }
        XCTAssertEqual(local("本周阅读多久"), .activityReport(.init(period: .week, offset: 0, title: "阅读", unit: .minutes)))
        guard case .agenda(let item) = local("明早八点提醒我带合同") else { return XCTFail() }
        XCTAssertTrue(item.title.contains("带合同"))
        XCTAssertEqual(BookPeriod.calendar.component(.hour, from: item.date), 8)
        for phrase in ["把开会提醒推迟半小时", "取消明天八点的闹钟"] {
            guard case .changeAgenda = local(phrase) else { XCTFail(phrase); continue }
        }
    }

    func testLocalLookupsAndScopedResearch() {
        XCTAssertEqual(StickerPrompt.parse("做个表情包 下班啦")?.text, "下班啦")
        XCTAssertEqual(OfflineLookup.parse("查聊天 地铁"), .history("地铁"))
        XCTAssertEqual(OfflineLookup.parse("查记忆 咖啡"), .memory("咖啡"))
        let plan = ResearchPrompt.parse("问一下 Codex，离线记账怎样防止重复写入")
        XCTAssertEqual(plan?.method, "codex")
        XCTAssertEqual(plan?.question, "离线记账怎样防止重复写入")
    }
}
