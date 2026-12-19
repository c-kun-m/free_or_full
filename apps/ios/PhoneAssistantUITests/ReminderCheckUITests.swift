import XCTest

final class ReminderCheckUITests: XCTestCase {
    @MainActor
    func testPreviewDraftIsPrivateAndRequiresConfirmation() {
        let app = XCUIApplication()
        app.launch()
        let tab = app.tabBars.buttons["今日"]
        guard tab.waitForExistence(timeout: 12) else { return XCTFail("Today unavailable") }
        tab.tap()
        let link = app.buttons["reminderCheck"]
        if !link.isHittable { app.swipeUp() }
        guard link.waitForExistence(timeout: 5) else { return XCTFail("Test guide unavailable") }
        link.tap()
        let button = app.buttons["sample-voiceNotice"]
        guard button.waitForExistence(timeout: 6) else { return XCTFail("Draft button unavailable") }
        let guide = XCTAttachment(screenshot: app.screenshot())
        guide.name = "Watch test guide"
        guide.lifetime = .keepAlways
        add(guide)
        button.tap()
        let title = app.textFields["agendaTitle"]
        XCTAssertTrue(title.waitForExistence(timeout: 6))
        XCTAssertEqual(title.value as? String, "记得带蓝色水杯")
        let speak = app.switches["speakAgenda"].firstMatch
        let hide = app.switches["hideAgendaDetails"].firstMatch
        if !speak.isHittable { app.swipeUp() }
        guard speak.waitForExistence(timeout: 4), hide.exists else { return XCTFail("Privacy controls unavailable") }
        XCTAssertEqual(speak.value as? String, "1")
        let toggle = hide.switches.firstMatch
        if toggle.exists { toggle.tap() } else { hide.tap() }
        XCTAssertEqual(speak.value as? String, "0")
        XCTAssertFalse(speak.isEnabled)
        app.buttons["取消"].tap()
        XCTAssertTrue(button.waitForExistence(timeout: 5))
    }
}
