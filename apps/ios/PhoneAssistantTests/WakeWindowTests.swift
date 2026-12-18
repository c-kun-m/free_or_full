import XCTest
@testable import PhoneAssistant

final class WakeWindowTests: XCTestCase {
    func testOnlyTheRequestAfterTheMarkerCanEnterTheDraft() {
        var window = WakeWindow()
        for before in ["", "小", "小管", "我在介绍小管家", "今天花了多少钱", "管家", "小助理"] {
            XCTAssertNil(window.receive(before))
        }
        XCTAssertEqual(window.receive("小管家"), "")
        XCTAssertEqual(window.receive("小 管 家，我想"), "我想")
        XCTAssertEqual(window.receive("周围的声音。嘿小管家，午饭25元，车费3元。"), "午饭25元，车费3元")
        XCTAssertEqual(window.receive("小管家：第一句。你好小管家，第二句"), "第二句")
        XCTAssertNil(window.receive("识别修正，去掉唤醒词"))
        XCTAssertNil(window.candidate)
        XCTAssertNil(window.receive("小管家" + String(repeating: "长", count: 4096)))
    }

    func testWakeNeverDispatchesPaidRequestsWritesOrPersonalMemory() {
        XCTAssertNil(WakeWindow.query("今天花了多少钱", enabled: false))
        XCTAssertEqual(WakeWindow.query("今天花了多少钱", enabled: true), .spending(.day, 0))
        XCTAssertEqual(WakeWindow.query("明天有哪些行程", enabled: true), .upcoming(1))
        for message in ["问 Codex 今天花了多少钱", "联网查明天有哪些行程", "查记忆 咖啡",
                        "查聊天 地铁", "午饭25元", "把午饭改成28", "明早八点提醒我拿文件",
                        "聊天", "发给别人", "记账", "做个表情包 下班啦"] {
            XCTAssertNil(WakeWindow.query(message, enabled: true))
        }
    }
}
