import XCTest

final class ChannelFlowUITests: XCTestCase {
    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Synthetic " + name
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor
    private func reveal(_ element: XCUIElement, _ app: XCUIApplication) {
        for _ in 0..<3 where !element.isHittable { app.swipeUp() }
        XCTAssertTrue(element.isHittable, "Expected an accessible control in the current view")
    }

    @MainActor
    private func check(_ element: XCUIElement, contains word: String) {
        if element.exists && element.label.contains(word) { return }
        let text = NSPredicate(format: "exists == true AND label CONTAINS %@", word)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: text, evaluatedWith: element)], timeout: 10),
                       .completed, "Expected \(word)")
    }

    @MainActor
    private func checkLedgerTransition(_ app: XCUIApplication) {
        XCTAssertTrue(app.buttons["closeSpendingReport"].waitForNonExistence(timeout: 10))
        XCTAssertTrue(app.buttons["channelFilter"].waitForExistence(timeout: 12))
        XCTAssertEqual(app.state, .runningForeground)
        XCTAssertTrue(app.tabBars.buttons["今日"].isSelected)
    }

    @MainActor
    private func ask(_ app: XCUIApplication, _ phrase: String, expected: String, tag: String) {
        let input = app.descendants(matching: .any)["messageInput"].firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        enter(phrase, in: input)
        let submit = app.buttons["sendMessage"]
        let reply = app.staticTexts["dayReply"]
        XCTAssertTrue(submit.isEnabled)
        // End-to-end accessibility observation, including XCTest tap and
        // quiescence. Do not compare this number with in-process SQLite times.
        let start = DispatchTime.now().uptimeNanoseconds
        submit.tap()
        check(reply, contains: expected)
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        print("PA_CHANNEL_UI \(tag) tap_to_accessible_ms=\(Double(elapsed) / 1_000_000)")
        XCTAssertFalse(reply.label.contains("未发送"))
    }

    @MainActor
    func testLocalQuestionReviewRefreshAndFilteredDetails() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let today = app.tabBars.buttons["今日"]
        XCTAssertTrue(today.waitForExistence(timeout: 18))
        let chat = app.tabBars.buttons["聊天"]
        let total = app.staticTexts["expenseTotal"]
        today.tap()
        check(total, contains: "68.00")
        chat.tap()
        ask(app, "今天微信花了多少钱", expected: "2 笔，共 28 元", tag: "wechat")
        let reply = app.staticTexts["dayReply"]
        XCTAssertTrue(reply.label.contains("1 条微信扣款待核对"))
        XCTAssertTrue(reply.label.contains("1 笔支出未标注渠道"))
        XCTAssertFalse(reply.label.contains("12 元"))
        capture(app, "channel answer")
        let expand = app.buttons["expandSpendingReport"]
        expand.tap()
        let narrative = app.staticTexts["spendingNarrative"]
        check(narrative, contains: "28 元")
        let amount = app.staticTexts["reportAmount"].firstMatch
        check(amount, contains: "合计 28 元")
        XCTAssertTrue(app.buttons["openUnmarkedExpenses"].exists)
        let review = app.buttons["openScopedReview"]
        reveal(review, app)
        capture(app, "channel before review")
        review.tap()
        check(app.staticTexts["paymentFilteredCount"], contains: "1")
        XCTAssertFalse(app.buttons["reviewPaymentBatch"].exists, "Yesterday must stay outside this review")
        XCTAssertFalse(app.buttons["jumpToPaymentSources"].exists)
        let confirm = app.buttons["reviewPayment"].firstMatch
        reveal(confirm, app)
        capture(app, "channel pending")
        confirm.tap()
        let save = app.buttons["saveExpenses"]
        XCTAssertTrue(save.waitForExistence(timeout: 8))
        let picker = app.descendants(matching: .any)["expenseChannel"].firstMatch
        reveal(picker, app)
        capture(app, "channel confirmation")
        XCTAssertTrue((picker.label + (picker.value as? String ?? "")).contains("微信支付"), picker.debugDescription)
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 8))
        let back = app.buttons["leavePaymentReview"]
        XCTAssertTrue(back.waitForExistence(timeout: 8))
        back.tap()
        check(narrative, contains: "3 笔，共 40 元")
        check(amount, contains: "合计 40 元")
        XCTAssertFalse(app.buttons["openScopedReview"].exists)
        capture(app, "channel after review")
        let unmarked = app.buttons["openUnmarkedExpenses"]
        reveal(unmarked, app)
        unmarked.tap()
        checkLedgerTransition(app)
        check(total, contains: "40.00")
        let reset = app.buttons["clearLedgerFilter"]
        XCTAssertTrue(reset.waitForExistence(timeout: 6))
        check(app.buttons["channelFilter"], contains: "渠道未标注")
        capture(app, "channel unmarked")
        reset.tap()
        check(total, contains: "80.00")
        capture(app, "channel total")
        // Check the two menus independently of the filter supplied by chat.
        let channels = app.buttons["channelFilter"]
        channels.tap()
        let cash = app.buttons["现金"].firstMatch
        XCTAssertTrue(cash.waitForExistence(timeout: 6))
        cash.tap()
        check(total, contains: "暂无已确认记录")
        check(channels, contains: "现金")
        reset.tap()
        check(total, contains: "80.00")
        let categories = app.buttons["categoryFilter"]
        categories.tap()
        let food = app.buttons["餐饮"].firstMatch
        XCTAssertTrue(food.waitForExistence(timeout: 6))
        food.tap()
        check(total, contains: "25.00")
        check(categories, contains: "餐饮")
        reset.tap()
        check(total, contains: "80.00")
        // Leave Today two levels deep. Going back to chat must preserve
        // the stack until the next explicit request to show ledger details.
        let settings = app.buttons["bookSettings"]
        reveal(settings, app)
        settings.tap()
        let backup = app.buttons["archiveBook"]
        XCTAssertTrue(backup.waitForExistence(timeout: 8))
        backup.tap()
        let archive = app.navigationBars["加密备份与恢复"]
        XCTAssertTrue(archive.waitForExistence(timeout: 8))
        chat.tap()
        check(reply, contains: "3 笔，共 40 元")
        today.tap()
        XCTAssertTrue(archive.waitForExistence(timeout: 8))
        chat.tap()
        app.buttons["关闭本机结果"].tap()
        ask(app, "今天微信交通花了多少", expected: "1 笔，共 3 元", tag: "transport")
        expand.tap()
        let entries = app.buttons["reportEntries"]
        XCTAssertTrue(entries.waitForExistence(timeout: 8))
        reveal(entries, app)
        entries.tap()
        checkLedgerTransition(app)
        XCTAssertFalse(archive.exists)
        check(total, contains: "3.00")
        check(app.buttons["channelFilter"], contains: "微信支付")
        check(app.buttons["categoryFilter"], contains: "交通")
        capture(app, "channel transport")
        reset.tap()
        check(total, contains: "80.00")
        chat.tap()
        app.buttons["关闭本机结果"].tap()
        ask(app, "昨天还有哪些消费没确认", expected: "2 条扣款待核对", tag: "pending")
        expand.tap()
        check(app.staticTexts["reviewRefunds"], contains: "20 元")
        XCTAssertFalse(amount.exists)
        XCTAssertFalse(entries.exists)
        capture(app, "channel refund")
        app.buttons["closeSpendingReport"].tap()
        XCTAssertTrue(app.buttons["closeSpendingReport"].waitForNonExistence(timeout: 8))
        XCTAssertTrue(chat.isSelected, "Closing without choosing a detail must leave the current tab alone")
    }
}
