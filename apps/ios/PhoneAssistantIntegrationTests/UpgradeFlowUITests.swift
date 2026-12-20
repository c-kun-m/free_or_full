import XCTest

#if targetEnvironment(simulator)
/// Executed by an external runner on one new, empty simulator. The host
/// installs the previous and new archives in sequence, without uninstalling.
final class UpgradeFlowUITests: XCTestCase {
    @MainActor
    private func check(_ element: XCUIElement, contains text: String) {
        if element.exists && element.label.contains(text) { return }
        let desired = NSPredicate(format: "exists == YES AND label CONTAINS %@", text)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: desired, evaluatedWith: element)], timeout: 10),
                       .completed, "Missing expected synthetic value")
    }

    @MainActor
    func testSeedLegacyLedger() {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.phoneassistant.mobile")
        app.launch()
        let today = app.tabBars.buttons["今日"]
        XCTAssertTrue(today.waitForExistence(timeout: 15))
        today.tap()
        let total = app.staticTexts["expenseTotal"]
        check(total, contains: "0.00")
        XCTAssertFalse(app.buttons["channelFilter"].exists)
        print("Ledger upgrade empty")
        app.buttons["addExpense"].tap()
        let amount = app.textFields["expenseAmount"]
        XCTAssertTrue(amount.waitForExistence(timeout: 8))
        amount.tap()
        amount.typeText("40")
        enter("微信消费", in: app.textFields["expenseTitle"])
        let save = app.buttons["saveExpenses"]
        XCTAssertTrue(save.isEnabled)
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 8))
        check(total, contains: "40.00")
        app.terminate()
        print("Ledger upgrade seeded")
    }

    @MainActor
    func testReadAndRetagLegacyLedger() {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.phoneassistant.mobile")
        app.launch()
        let today = app.tabBars.buttons["今日"]
        XCTAssertTrue(today.waitForExistence(timeout: 15))
        today.tap()
        let total = app.staticTexts["expenseTotal"]
        check(total, contains: "40.00")
        let channel = app.buttons["channelFilter"]
        check(channel, contains: "全部渠道")
        print("Ledger upgrade preserved")
        app.tabBars.buttons["聊天"].tap()
        let input = app.descendants(matching: .any)["messageInput"].firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 8))
        enter("今天微信花了多少钱", in: input)
        let submit = app.buttons["sendMessage"]
        submit.tap()
        let reply = app.staticTexts["dayReply"]
        check(reply, contains: "暂无已确认的微信支出记录")
        XCTAssertTrue(reply.label.contains("1 笔支出未标注渠道"))
        app.buttons["expandSpendingReport"].tap()
        let unmarked = app.buttons["openUnmarkedExpenses"]
        XCTAssertTrue(unmarked.waitForExistence(timeout: 8))
        unmarked.tap()
        check(channel, contains: "渠道未标注")
        check(total, contains: "40.00")
        let row = app.buttons["expenseRow"].firstMatch
        for _ in 0..<3 where !row.isHittable { app.swipeUp() }
        XCTAssertTrue(row.isHittable)
        XCTAssertTrue(row.label.contains("微信消费"))
        print("Ledger upgrade unmarked")
        row.tap()
        let picker = app.buttons["expenseChannel"]
        XCTAssertTrue(picker.waitForExistence(timeout: 8))
        if !picker.isHittable { app.swipeUp() }
        XCTAssertEqual(picker.value as? String, "未标注")
        picker.tap()
        let payment = app.buttons["微信支付"].firstMatch
        XCTAssertTrue(payment.waitForExistence(timeout: 8))
        payment.tap()
        XCTAssertEqual(picker.value as? String, "微信支付")
        let save = app.buttons["saveExpenses"]
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 8))
        if !total.isHittable { app.swipeDown() }
        check(total, contains: "暂无已确认记录")
        app.buttons["clearLedgerFilter"].tap()
        check(total, contains: "40.00")
        app.tabBars.buttons["聊天"].tap()
        check(reply, contains: "1 笔，共 40 元")
        XCTAssertFalse(reply.label.contains("未标注"))
        print("Ledger upgrade retagged")
        app.terminate()
        app.launch()
        XCTAssertTrue(input.waitForExistence(timeout: 12))
        enter("今天微信花了多少钱", in: input)
        submit.tap()
        check(reply, contains: "1 笔，共 40 元")
        XCTAssertFalse(reply.label.contains("未标注"))
        today.tap()
        check(total, contains: "40.00")
        app.terminate()
        print("Ledger upgrade reopened")
    }
}
#endif
