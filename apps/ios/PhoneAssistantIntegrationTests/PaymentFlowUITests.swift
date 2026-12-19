import XCTest

final class PaymentFlowUITests: XCTestCase {
    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Synthetic " + name
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor
    func testIntentToReviewToTodayTotal() {
        let app = XCUIApplication()
        app.launch()
        let tab = app.tabBars.buttons["今日"]
        guard tab.waitForExistence(timeout: 15) else { return XCTFail("Synthetic intent delivery failed") }
        tab.tap()
        let total = app.staticTexts["expenseTotal"]
        XCTAssertTrue(total.waitForExistence(timeout: 5))
        XCTAssertTrue(total.label.contains("0.00"))
        let inbox = app.buttons["paymentInbox"]
        if !inbox.isHittable { app.swipeUp() }
        guard inbox.waitForExistence(timeout: 5) else { return XCTFail("No payment inbox") }
        inbox.tap()
        let batch = app.buttons["reviewPaymentBatch"]
        guard batch.waitForExistence(timeout: 6) else { return XCTFail("Expected two reviewable debits") }
        XCTAssertTrue(batch.label.contains("2"))
        capture(app, "payment inbox")
        batch.tap()
        let save = app.buttons["saveExpenses"]
        guard save.waitForExistence(timeout: 6) else { return XCTFail("Cannot open review sheet") }
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS '37.50'")).firstMatch.exists)
        XCTAssertFalse(app.buttons["再记一笔"].exists)
        capture(app, "payment review")
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 6))
        XCTAssertTrue(batch.waitForNonExistence(timeout: 6))
        let nav = app.navigationBars["交易线索"]
        guard nav.waitForExistence(timeout: 5) else { return XCTFail("No inbox after saving") }
        let missing = app.staticTexts["missingPaymentBody-wechat"]
        let header = app.staticTexts["paymentHeaderMismatch"]
        for _ in 0..<3 where !header.isHittable { app.swipeUp() }
        XCTAssertTrue(missing.waitForExistence(timeout: 5))
        XCTAssertTrue(header.waitForExistence(timeout: 5))
        XCTAssertTrue(missing.label.contains("正文为空 1 次"))
        XCTAssertTrue(header.label.contains("支付标题未匹配 1 次"))
        capture(app, "payment field checks")
        nav.buttons.element(boundBy: 0).tap()
        guard total.waitForExistence(timeout: 6) else { return XCTFail("Today unavailable") }
        XCTAssertTrue(total.label.contains("37.50"), total.label)
        capture(app, "today after saving")
    }
}
