import XCTest

final class PaymentSetupTests: XCTestCase {
    @MainActor
    func testOpenPaymentGuideWithoutEnablingSources() {
        let app = XCUIApplication()
        app.launch()
        let tab = app.tabBars.buttons["今日"]
        guard tab.waitForExistence(timeout: 12) else { return XCTFail("Today unavailable") }
        tab.tap()
        let link = app.buttons["paymentInbox"]
        if !link.isHittable { app.swipeUp() }
        guard link.waitForExistence(timeout: 5) else { return XCTFail("Inbox unavailable") }
        link.tap()
        XCTAssertTrue(app.navigationBars["交易线索"].waitForExistence(timeout: 5))
        for name in ["wechat", "bank"] {
            let control = app.switches["paymentSource-" + name].firstMatch
            XCTAssertTrue(control.waitForExistence(timeout: 3))
            XCTAssertEqual(control.value as? String, "0")
        }
        let help = app.buttons["paymentSetup"]
        if !help.isHittable { app.swipeUp() }
        guard help.waitForExistence(timeout: 5) else { return XCTFail("No setup guide") }
        help.tap()
        XCTAssertTrue(app.navigationBars["通知自动化"].waitForExistence(timeout: 5))
        let instructions = app.staticTexts["paymentCheckOnlyHelp"]
        if !instructions.isHittable { app.swipeUp() }
        XCTAssertTrue(instructions.waitForExistence(timeout: 5))
        XCTAssertTrue(instructions.label.contains("关闭「仅检查，不保存」"))
        let sample = XCTAttachment(screenshot: app.screenshot())
        sample.name = "Shortcut setup"
        sample.lifetime = .keepAlways
        add(sample)
    }
}
